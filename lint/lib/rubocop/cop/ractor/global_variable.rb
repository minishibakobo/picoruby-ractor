module RuboCop
  module Cop
    module Ractor
      # A Ractor other than the main one can not touch a global variable, but for a few that each has of its own.
      #
      #   Ractor.new { $setting }          # bad
      #   Ractor.new($setting) { |s| s }   # good
      class GlobalVariable < Base
        def on_gvar(node)
          name = node.children.first.to_s
          return if aliased?(name)

          range = node.loc.respond_to?(:name) && node.loc.name ? node.loc.name : node
          report(node, "The global variable #{name} inside a Ractor", range: range) do |target|
            next if target.own_global?(name)

            node.parent&.defined_type? ? target.outcome(:global_variable_defined) : :raise
          end
        end
        alias on_gvasgn on_gvar

        private

        # `alias $debug $DEBUG`: it may be another name of one that each Ractor has
        def aliased?(name)
          processed_source.ast.each_node(:alias).any? { |a| a.children.first.gvar_type? && a.children.first.children.first.to_s == name }
        end
      end
    end
  end
end
