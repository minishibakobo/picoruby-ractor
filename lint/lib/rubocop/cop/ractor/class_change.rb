module RuboCop
  module Cop
    module Ractor
      # A Ractor changes a class, a constant or a method of the program, or gives itself an instance variable: classes
      # belong to the main Ractor, and a Ractor object does not change.
      #
      #   Ractor.new { Shop.define_method(:open) { true } }   # bad
      #   Ractor.new { @open = true }                         # bad
      #   Ractor.new { open = true }                          # good
      #
      # Of `@x ||= 1` in a method of a class nothing is said: it writes only the first time, which may be before. Nor of
      # class_eval that defines nothing, or of a constant that this file does not show to be a class.
      class ClassChange < Base
        CHANGES = %i[define_method alias_method remove_method undef_method include prepend extend attr_accessor attr_reader
                     attr_writer const_set remove_const class_variable_set instance_variable_set].freeze
        EVALS = %i[class_eval module_eval class_exec module_exec].freeze

        def on_send(node)
          name = node.receiver.short_name.to_s if node.receiver&.const_type?
          return unless name && class?(name) && changes?(node, name)

          say(node, "#{name} cannot be changed inside a Ractor", :change_class_inside)
        end

        def on_class(node) = say(node, 'A class cannot be defined inside a Ractor', :define_class_inside, node.identifier)
        alias on_module on_class

        def on_casgn(node) = say(node, "The constant #{node.children[1]} cannot be written inside a Ractor", :constant_write_inside)

        def on_def(node)
          say(node, 'A method cannot be defined inside a Ractor', :define_method_inside, node.loc.name) if right_in_ractor?(node)
        end

        def on_cvasgn(node)
          say(node, "The class variable #{node.children.first} cannot be written inside a Ractor", :class_variable_write_inside) unless maybe?(node)
        end

        def on_ivasgn(node)
          if right_in_ractor?(node)
            return say(node, "#{node.children.first} cannot be written in the block of a Ractor", :ractor_ivar_write)
          end
          return if maybe?(node) || !of_class?(node)

          say(node, "The instance variable #{node.children.first} of a class cannot be written inside a Ractor", :class_ivar_write_inside)
        end

        private

        def say(node, message, behaviour, range = node) = report(node, message, range: range) { |target| target.outcome(behaviour) }

        def class?(name)
          return true if program.classes_of(name).any?

          program.writes_of(name).empty? && PicoRubyRactor::Target.known_constants.include?(name)
        end

        def changes?(node, name)
          return true if CHANGES.include?(node.method_name)
          return node.block_node && defines?(node.block_node) if EVALS.include?(node.method_name)

          node.assignment_method? && writer?(name, node.method_name.to_s.delete_suffix('=').to_sym)
        end

        def defines?(block)
          block.each_descendant(:any_def, :alias).any? ||
            block.each_descendant(:send).any? { |call| call.receiver.nil? && CHANGES.include?(call.method_name) }
        end

        # `class << self; attr_accessor :rate; end`
        def writer?(name, attribute)
          program.classes_of(name).flat_map { |c| c.each_descendant(:sclass).to_a }.any? do |own|
            own.each_descendant(:send).any? do |call|
              %i[attr_accessor attr_writer].include?(call.method_name) &&
                call.arguments.any? { |a| a.type?(:sym, :str) && a.value.to_sym == attribute }
            end
          end
        end

        # A def as a statement of the block itself. In another block it may be of a class made there
        def right_in_ractor?(node)
          around = node.each_ancestor(:any_block, :any_def, :class, :module, :sclass).first
          program.ractor_block?(around)
        end

        def maybe?(node) = node.parent&.type?(:or_asgn, :and_asgn)

        # Whether self is a class there: a method of the class itself, not in a block that may have another self
        def of_class?(node)
          method = node.each_ancestor(:any_block, :any_def).first
          return false unless method&.any_def_type?

          (method.defs_type? && method.receiver.self_type?) || method.each_ancestor.first(2).any?(&:sclass_type?)
        end
      end
    end
  end
end
