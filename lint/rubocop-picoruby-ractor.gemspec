Gem::Specification.new do |spec|
  spec.name = 'rubocop-picoruby-ractor'
  spec.version = '0.1.0'
  spec.authors = ['bash0C7']
  spec.license = 'MIT'
  spec.summary = 'Tells what a program that uses Ractor may do in each environment of PicoRuby, and in CRuby'
  spec.homepage = 'https://github.com/minishibakobo/picoruby-ractor'
  spec.required_ruby_version = '>= 3.1'
  spec.files = Dir['{lib,config,capabilities}/**/*']
  spec.metadata = { 'default_lint_roller_plugin' => 'RuboCop::PicoRubyRactor::Plugin', 'rubygems_mfa_required' => 'true' }
  spec.add_dependency 'lint_roller', '~> 1.1'
  spec.add_dependency 'rubocop', '>= 1.72', '< 2'
end
