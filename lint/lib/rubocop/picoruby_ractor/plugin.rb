require 'lint_roller'

module RuboCop
  module PicoRubyRactor
    class Plugin < LintRoller::Plugin
      def about
        LintRoller::About.new(name: 'rubocop-picoruby-ractor', version: '0.1.0',
                              homepage: 'https://github.com/minishibakobo/picoruby-ractor',
                              description: 'What a program that uses Ractor may do in each environment')
      end

      def supported?(context) = context.engine == :rubocop

      def rules(_context)
        LintRoller::Rules.new(type: :path, config_format: :rubocop, value: File.expand_path('../../../config/default.yml', __dir__))
      end
    end
  end
end
