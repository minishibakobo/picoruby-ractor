module RuboCop
  module Cop
    module Ractor
      # What the cops of this department share: the environments, and one offense for all of them that weighs as much
      # as the worst and names each.
      class Base < RuboCop::Cop::Base
        exclude_from_registry

        ORDER = %w[info refactor convention warning error fatal].freeze
        WORDS = { raise: '必ず例外になる', rescued: '例外になる（rescueの中）', differ: '例外は出ず、結果が変わる',
                  stall: '同じVMのRactorを止めることがある', slow: '重い' }.freeze
        FINE = { ok: '問題なし', unreached: '通らない' }.freeze

        def on_new_investigation
          super
          @program = nil
        end

        # The lists are not among the files that RuboCop keys its cache by
        def external_dependency_checksum = Digest::SHA256.hexdigest(targets.map(&:digest).join)

        private

        def program = @program ||= PicoRubyRactor::Program.new(processed_source.ast)

        def targets
          @targets ||= Array(cop_config['Targets']).map do |entry|
            PicoRubyRactor::Target.load(entry, config.base_dir_for_path_parameters)
          end
        end

        def level_of(outcome, target)
          levels = cop_config['Levels'].fetch(cop_config['Package']) do |package|
            raise ValidationError, "Ractor/Package: #{package} は app か gem です。"
          end
          (target.levels[outcome.to_s] || levels.fetch(outcome.to_s)).to_s
        end

        # The block gives the outcome in one target. Nothing is said when all are fine.
        def report(node, message, range: node, ractor: true)
          outcomes = targets.to_h do |target|
            here = ractor ? program.in_ractor?(node, target) : program.reached?(node, target)
            outcome = here ? yield(target) || :ok : :unreached
            outcome = :rescued if outcome == :raise && program.rescued?(node)
            [target, outcome]
          end
          bad = outcomes.reject { |_, outcome| %i[ok unreached].include?(outcome) }
          return if bad.empty?

          levels = bad.to_h { |target, outcome| [target, level_of(outcome, target)] }
          said = outcomes.keys.group_by { |t| levels[t] ? "#{levels[t]} #{WORDS[outcomes[t]]}" : FINE[outcomes[t]] }
                         .map { |words, list| "#{words}: #{list.map(&:name).join('、')}" }
          worst = levels.values.max_by { |level| ORDER.index(level) || 0 }
          add_offense(range, message: "#{message}（#{said.join('／')}）", severity: worst.to_sym)
        end
      end
    end
  end
end
