module RuboCop
  module PicoRubyRactor
    # What a file says of its Ractors: which code runs in one, and which code an environment comes to at all.
    #
    # Only what is certain from the file is followed: the blocks of Ractor.new, and the methods of this file that such
    # code calls by name without a receiver, or on a class by its name. What send, a variable or another file brings
    # in stays unknown, and nothing is said of it.
    class Program
      extend NodePattern::Macros

      # Methods of a Ractor itself, which a block calls without a receiver
      OWN_METHODS = %i[receive recv send value join name close default_port monitor unmonitor inspect to_s].freeze
      JUMPS = %i[return next break].freeze

      # @!method ractor_new?(node)
      def_node_matcher :ractor_new?, '(send (const {nil? cbase} :Ractor) :new ...)'
      # @!method made_ractor?(node)
      def_node_matcher :made_ractor?, <<~PATTERN
        {
          (send (const {nil? cbase} :Ractor) {:new :current :main} ...)
          (send (const (const {nil? cbase} :Ractor) :Port) :new)
        }
      PATTERN
      # @!method supports(node)
      def_node_matcher :supports, '(send (const {nil? cbase} :Ractor) :supports? (sym $_))'
      # @!method engine_is(node)
      def_node_matcher :engine_is, '(send (const {nil? cbase} :RUBY_ENGINE) ${:== :!=} (str $_))'

      attr_reader :ast

      def initialize(ast)
        @ast = ast
        @defs = Hash.new { |h, k| h[k] = [] }
        @constants = Hash.new { |h, k| h[k] = [] }
        @classes = Hash.new { |h, k| h[k] = [] }
        @blocks = []
        @running = {}
        index(ast) if ast
      end

      attr_reader :blocks

      # The nodes that write the constant of that name in this file: [casgn]
      def writes_of(name) = @constants.fetch(name.to_s, [])
      def classes_of(name) = @classes.fetch(name.to_s, [])
      def defines?(name) = @constants.key?(name.to_s) || @classes.key?(name.to_s)
      def method_here?(name) = @defs.any? { |(_, _, n), _| n == name }

      # Whether the target comes to this node in a Ractor
      def in_ractor?(node, target)
        running = running_in(target)
        bodies_around(node).any? { |b| running.include?(b) } && reached?(node, target)
      end

      # The blocks and methods in whose body the node stands; the arguments of a call are not in its block
      def bodies_around(node)
        child = node
        node.each_ancestor.select do |parent|
          inside = (parent.any_block_type? || parent.any_def_type?) && parent.body.equal?(child)
          child = parent
          inside
        end
      end

      # False when a condition on Ractor.supports? or RUBY_ENGINE keeps the target away from the node
      def reached?(node, target)
        child = node
        node.each_ancestor do |parent|
          return false unless into?(parent, child, target)

          child = parent
        end
        true
      end

      # Whether the code in the Ractor stands in something that rescues
      def rescued?(node)
        child = node
        node.each_ancestor do |parent|
          return true if parent.rescue_type? && parent.children.first.equal?(child)
          return false if parent.any_block_type? && ractor_block?(parent)

          child = parent
        end
        false
      end

      def ractor_block?(node) = node&.any_block_type? && ractor_new?(node.send_node)

      # Whether the node is a Ractor or a Port by what this file shows
      def ractor_object?(node)
        value = value_of(node) or return false
        value = value.send_node if value.any_block_type?
        return ractor_object?(value.receiver) if value.send_type? && value.method?(:default_port) && value.receiver

        made_ractor?(value)
      end

      # The only value of a local variable: the node written to it, when nothing else is
      def value_of(node)
        return node unless node&.lvar_type?

        scope = node.each_ancestor(:any_def, :class, :module).first || @ast
        writes = scope.each_node(:lvasgn, :arg, :optarg, :kwarg, :kwoptarg, :blockarg, :restarg, :kwrestarg)
                      .select { |n| n.children.first == node.children.first }
        writes.one? && writes.first.lvasgn_type? && !writes.first.parent.op_asgn_type? && !loose?(writes.first) ? writes.first.children[1] : nil
      end

      # The class that the node is written in, or ''
      def class_of(node)
        node.each_ancestor(:class, :module).map { |c| c.identifier.source.delete_prefix('::') }.reverse.join('::')
      end

      private

      # Written by `a, b = ` or `rescue => e`: there is no value to look at
      def loose?(write) = write.children[1].nil?

      def index(ast)
        ast.each_node do |node|
          case node.type
          when :casgn then @constants[node.children[1].to_s] << node
          when :class, :module then @classes[node.identifier.source.delete_prefix('::').split('::').last] << node
          when :def, :defs then @defs[key_of(node)] << node if key_of(node)
          when :block, :numblock, :itblock then @blocks << node if ractor_new?(node.send_node)
          end
        end
      end

      def key_of(node)
        return if node.defs_type? && !node.receiver.self_type?

        singleton = node.defs_type? || node.each_ancestor.first(2).any?(&:sclass_type?)
        [class_of(node), singleton, node.method_name]
      end

      def running_in(target)
        @running[target.digest] ||= begin
          found = Set.new.compare_by_identity
          queue = @blocks.select { |b| reached?(b, target) }
          while (body = queue.shift)
            next unless found.add?(body)

            body.body&.each_node(:send) do |call|
              defs = called(call)
              queue << defs.first if defs.one? && reached?(call, target)
            end
          end
          found
        end
      end

      # The methods of this file that a call names; more than one when it can not be told which
      def called(call)
        to = call.receiver
        if to.nil?
          return [] if OWN_METHODS.include?(call.method_name)

          at = call.each_ancestor(:any_def).first
          from, singleton = key_of(at) if at
          own = @defs.fetch([from, singleton, call.method_name], []) if from && !from.empty?
          own.nil? || own.empty? ? @defs.fetch(['', false, call.method_name], []) : own
        elsif to.const_type?
          key = call.method?(:new) ? [false, :initialize] : [true, call.method_name]
          name = to.source.delete_prefix('::')
          @defs.select { |(path, *rest), _| rest == key && (path == name || path.end_with?("::#{name}")) }.values.flatten(1)
        else
          []
        end
      end

      def into?(parent, child, target)
        case parent.type
        when :if
          condition, yes, no = *parent
          return true if child.equal?(condition)

          known = truth(condition, target)
          !((child.equal?(yes) && known == false) || (child.equal?(no) && known == true))
        when :and then child.equal?(parent.rhs) ? truth(parent.lhs, target) != false : true
        when :or then child.equal?(parent.rhs) ? truth(parent.lhs, target) != true : true
        when :begin, :kwbegin
          parent.children.take_while { |c| !c.equal?(child) }.none? { |c| c.is_a?(AST::Node) && leaves?(c, target) }
        else true
        end
      end

      # `return unless Ractor.supports?(:socket)`: whether the target goes no further than this statement
      def leaves?(node, target)
        case node.type
        when *JUMPS then true
        when :send then node.receiver.nil? && %i[raise exit abort].include?(node.method_name)
        when :begin then node.children.any? { |c| leaves?(c, target) }
        when :if
          condition, yes, no = *node
          known = truth(condition, target)
          taken = known.nil? ? [yes, no] : [known ? yes : no]
          taken.all? { |branch| branch && leaves?(branch, target) }
        else false
        end
      end

      # What a condition is in the target: true, false, or nil when that is not known
      def truth(node, target)
        case node.type
        when :true then true
        when :false, :nil then false
        when :begin then node.children.one? ? truth(node.children.first, target) : nil
        when :and
          left, right = truth(node.lhs, target), truth(node.rhs, target)
          return false if left == false || right == false

          left && right ? true : nil
        when :or
          left, right = truth(node.lhs, target), truth(node.rhs, target)
          return true if left || right

          left == false && right == false ? false : nil
        when :send
          if node.method?(:!)
            inner = truth(node.receiver, target)
            inner.nil? ? nil : !inner
          elsif (feature = supports(node))
            target.supports?(feature)
          else
            sign, engine = engine_is(node)
            (target.engine == engine) == (sign == :==) if engine
          end
        end
      end
    end
  end
end
