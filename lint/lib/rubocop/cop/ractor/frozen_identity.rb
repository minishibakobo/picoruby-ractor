module RuboCop
  module Cop
    module Ractor
      # A frozen object goes to another Ractor as it is in CRuby, and as a copy where nothing is shared: its contents
      # are the same, and equal? says no.
      #
      #   Ractor.new(NAME) { |name| name.equal?(NAME) }   # bad
      #   Ractor.new(NAME) { |name| name == NAME }        # good
      #
      # Said only of a block's argument that is known to be a frozen String, Array or Hash. A Port or a Ractor stays the
      # same object everywhere.
      class FrozenIdentity < Base
        RESTRICT_ON_SEND = %i[equal? object_id __id__].freeze

        def on_send(node)
          return unless [node.receiver, node.first_argument].compact.any? { |n| frozen_argument?(n) }

          report(node, "#{node.method_name} on a frozen object that was passed to a Ractor") { |target| target.outcome(:frozen_identity_inside) }
        end

        private

        def frozen_argument?(node)
          return false unless node.lvar_type?

          block = node.each_ancestor(:block).find { |b| program.ractor_block?(b) } or return false
          at = block.arguments.to_a.index { |a| (a.arg_type? || a.procarg0_type?) && a.source == node.source } or return false
          given = block.send_node.arguments.reject { |a| a.hash_type? && !a.braces? }
          return false if given.first(at + 1).any?(&:splat_type?) || given[at].nil?

          frozen?(given[at])
        end

        def frozen?(node)
          node = program.value_of(node)
          return false if node.nil?

          if node.const_type?
            writes = program.writes_of(node.short_name)
            return writes.one? && !writes.first.expression.nil? && frozen?(writes.first.expression)
          end
          node.send_type? && node.method?(:freeze) && %i[str dstr array hash].include?(node.receiver&.type)
        end
      end
    end
  end
end
