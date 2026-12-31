module RuboCop
  module Cop
    module Ractor
      # A Ractor other than the main one can not read a constant that holds something unshareable. Whether a String is
      # shareable differs: PicoRuby does not know the magic comments of CRuby.
      #
      #   LIST = [1]
      #   Ractor.new { LIST }   # bad
      #
      # Said only of constants that this file writes once, with a value that can be told, and of ENV and the like.
      class UnshareableConstant < Base
        PLAIN = %i[int float sym nil true false rational complex].freeze
        MAKERS = { Array: %i[new], Hash: %i[new], String: %i[new], Object: %i[new], Proc: %i[new], Mutex: %i[new],
                   Queue: %i[new] }.freeze

        def on_const(node)
          return if node.parent&.casgn_type? && node.parent.children.first.equal?(node)

          name = node.short_name.to_s
          if program.defines?(name)
            write = only_write(node) or return
            report(node, "The constant #{name}, read inside a Ractor, holds something that cannot be shared") { |target| :raise if shareable?(write.expression, target) == false }
          elsif node.namespace.nil? || node.namespace.cbase_type?
            report(node, "The constant #{name}, read inside a Ractor, holds something that cannot be shared") { |target| target.outcome("constant_#{name}") }
          end
        end

        private

        def only_write(node)
          name = node.short_name.to_s
          writes = program.writes_of(name)
          return unless writes.one? && program.classes_of(name).empty? && writes.first.expression
          return if made_shareable_later?(name)

          write = writes.first
          write if program.class_of(write).empty? || node.namespace || program.class_of(node) == program.class_of(write)
        end

        # LIST.freeze or Ractor.make_shareable(LIST) somewhere: what it holds then can not be told
        def made_shareable_later?(name)
          processed_source.ast.each_node(:send).any? do |call|
            of = call.method?(:make_shareable) ? call.first_argument : (call.receiver if call.method?(:freeze))
            of&.const_type? && of.short_name.to_s == name
          end
        end

        # true, false, or nil when it can not be told
        def shareable?(node, target)
          return true if PLAIN.include?(node.type)
          return true if comment?(:shareable_constant_value) && target.outcome(:shareable_constant_value_comment) == :ok

          case node.type
          when :str then comment?(:frozen_string_literal) && target.outcome(:frozen_string_literal_comment) == :ok
          when :dstr, :array, :hash then false
          when :regexp then target.outcome(:regexp_constant) == :ok
          when :any_block, :block then false if %i[proc lambda].include?(node.method_name) && node.receiver.nil?
          when :send then of_call(node, target)
          end
        end

        def of_call(node, target)
          to = node.receiver
          return frozen(to, target) if node.method?(:freeze) && to
          return false if node.method?(:dup) && %i[str dstr array hash].include?(to&.type)
          return unless to&.const_type?

          false if MAKERS.fetch(to.short_name, []).include?(node.method_name)
        end

        # What `value.freeze` is: only the outermost object is frozen
        def frozen(node, target)
          case node.type
          when :str, :dstr then true
          when :array then all(node.children, target)
          when :hash then all(node.pairs.flat_map(&:children), target) if node.children.all?(&:pair_type?)
          end
        end

        def all(nodes, target)
          found = nodes.map { |n| shareable?(n, target) }
          return false if found.include?(false)

          true if found.all?
        end

        def comment?(name)
          processed_source.comments.any? do |comment|
            value = MagicComment.parse(comment.text)
            next value.frozen_string_literal? if name == :frozen_string_literal

            value.shareable_constant_value && value.shareable_constant_value != 'none'
          end
        end
      end
    end
  end
end
