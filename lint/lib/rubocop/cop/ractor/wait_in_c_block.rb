module RuboCop
  module Cop
    module Ractor
      # Where Ractors share a VM, a wait in a block that a C function calls stops all of them. If the one it waits for
      # is among them, it never ends.
      #
      #   Hash.new { |hash, key| hash[key] = Ractor.receive }   # bad
      class WaitInCBlock < Base
        # @!method wait?(node)
        def_node_matcher :wait?, <<~PATTERN
          {
            (send {nil? (const {nil? cbase} :Ractor)} {:receive :recv} ...)
            (send (const {nil? cbase} :Ractor) :select ...)
          }
        PATTERN

        def on_block(node)
          call = node.send_node
          name = call.method?(:sort) ? 'sort' : ("#{call.receiver.source}.new" if call.method?(:new) && call.receiver&.const_type?)
          return unless ['Hash.new', 'Array.new', 'sort'].include?(name)

          node.body&.each_node(:send) do |wait|
            next unless wait?(wait)

            report(wait, "This waits inside the block of #{name}") { |target| target.outcome("wait_in_#{name}") }
          end
        end
        alias on_numblock on_block
        alias on_itblock on_block
      end
    end
  end
end
