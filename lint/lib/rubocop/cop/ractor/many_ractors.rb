module RuboCop
  module Cop
    module Ractor
      # So many Ractors at once that their memory counts, by what one that waits takes in the environment.
      #
      #   1000.times.map { Ractor.new { Ractor.receive } }   # 150 MB where each has a VM of its own
      class ManyRactors < Base
        def on_block(node)
          return unless program.ractor_block?(node)

          number = node.each_ancestor(:block).filter_map { |loop| count(loop.send_node) }.inject(:*) or return
          report(node.send_node, "This creates #{number} Ractors", ractor: false) do |target|
            :slow if number * target.ractor_kb > cop_config['MaxKilobytes']
          end
        end
        alias on_numblock on_block
        alias on_itblock on_block

        private

        def count(call)
          call = call.receiver while %i[map each each_with_index].include?(call.method_name) && call.receiver&.send_type?
          of = call.method?(:times) ? call.receiver : (call.first_argument if call.method?(:new) && call.receiver&.source == 'Array')
          return of.value if of&.int_type?

          range = call.receiver
          range = range.children.first if range&.begin_type?
          return unless range&.range_type? && range.begin&.int_type? && range.end&.int_type?

          range.end.value - range.begin.value + (range.irange_type? ? 1 : 0)
        end
      end
    end
  end
end
