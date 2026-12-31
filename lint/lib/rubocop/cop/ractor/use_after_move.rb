module RuboCop
  module Cop
    module Ractor
      # An object that went to another Ractor with move: true is no longer here. A method called on it raises, and so
      # does handing it to a method written in C.
      #
      #   ractor.send(text, move: true)
      #   log + text                      # bad
      #
      # Said of a local variable whose only value is made to be changed (a new String, Array or Hash), in the statements
      # after the one that surely sends it. What is frozen, or a number, stays usable.
      class UseAfterMove < Base
        MADE = %i[new dup clone].freeze
        INTO_C = %i[+ concat replace puts print].freeze

        def on_send(node)
          moved = node.first_argument
          return unless %i[send].include?(node.method_name) && moved&.lvar_type? && move?(node)
          return unless program.ractor_object?(node.receiver) && changeable?(program.value_of(moved))

          use, behaviour = first_use(node, moved.children.first)
          return unless use

          report(use, "#{use.source} is used after it was passed with move: true", ractor: false) { |target| target.outcome(behaviour) }
        end

        private

        def move?(node) = node.last_argument.hash_type? && node.last_argument.pairs.any? { |p| p.key.value == :move && p.value.true_type? }

        def changeable?(value)
          return false if value.nil?
          return true if value.type?(:array, :hash, :dstr)
          return !frozen_literals? if value.str_type?

          value.send_type? && (MADE.include?(value.method_name) && (value.receiver&.str_type? || made_here?(value.receiver)) ||
                               (value.receiver&.str_type? && %i[+@ *].include?(value.method_name)))
        end

        def made_here?(node) = node&.type?(:array, :hash) || %w[String Array Hash].include?(node&.source)

        def frozen_literals? = processed_source.comments.any? { |c| c.text.match?(/frozen_string_literal:\s*true/i) }

        # The first use in what follows, unless the name may have got another value before
        def first_use(node, name)
          following(node).each do |statement|
            [statement, *statement.each_descendant].each do |n|
              return if n.type?(:lvasgn, :arg, :optarg, :blockarg, :restarg, :kwarg, :kwoptarg) && n.children.first == name
              next unless n.lvar_type? && n.children.first == name

              behaviour = kind(n)
              return [n, behaviour] if behaviour
            end
          end
          nil
        end

        def following(node)
          child = node
          node.each_ancestor do |parent|
            return parent.children.drop_while { |c| !c.equal?(child) }.drop(1).grep(AST::Node) if parent.type?(:begin, :kwbegin)
            return [] unless parent.type?(:send, :lvasgn, :ivasgn)

            child = parent
          end
          []
        end

        def kind(node)
          parent = node.parent
          return :moved_splat if parent.splat_type?
          return :moved_argument if parent.begin_type? && parent.parent&.dstr_type?
          return unless parent.send_type?
          return :moved_receiver if node.equal?(parent.receiver)

          :moved_argument if INTO_C.include?(parent.method_name) && !program.method_here?(parent.method_name)
        end
      end
    end
  end
end
