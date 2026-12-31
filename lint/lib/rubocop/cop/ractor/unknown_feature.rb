module RuboCop
  module Cop
    module Ractor
      # Ractor.supports? says false to a name it does not know, so that a slip of the pen turns a branch off for good.
      class UnknownFeature < Base
        RESTRICT_ON_SEND = %i[supports?].freeze

        def on_send(node)
          name = program.supports(node) or return
          return if PicoRubyRactor::Target.known_features.include?(name.to_s) || targets.any? { |t| t.features.key?(name.to_s) }

          add_offense(node.first_argument, message: "どの環境の一覧にも #{name} がなく、いつもfalseになる", severity: :warning)
        end
      end
    end
  end
end
