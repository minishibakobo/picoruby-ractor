module RuboCop
  module Cop
    module Ractor
      # A Ractor that waits for its own end.
      #
      #   Ractor.current.join   # bad
      class WaitForItself < Base
        RESTRICT_ON_SEND = %i[join value].freeze

        # @!method current?(node)
        def_node_matcher :current?, '(send (const {nil? cbase} :Ractor) :current)'

        def on_send(node)
          return unless current?(node.receiver)

          report(node, "A Ractor waits for itself with #{node.method_name}", ractor: false) { |target| target.outcome(:wait_for_itself) }
        end
      end
    end
  end
end
