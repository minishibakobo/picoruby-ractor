# ruby run.rb [LIST=COMMAND ...]
#
# Holds the lint to its word. Each program of cases.rb is linted for each list, and run on the binary of that list:
#   ruby run.rb linux=build/linux/bin/picoruby cruby='/opt/ruby-4.1.0/bin/ruby -W0'
# Without a command for a list, the program is linted only. --list FILE NAME=COMMAND takes one list from a file.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'rubocop-picoruby-ractor'
require 'shellwords'
require_relative '../../test/probe'
require_relative 'cases'

FILE = (ARGV.slice!(0, 2).last if ARGV[0] == '--list')
COMMANDS = ARGV.to_h { |arg| arg.split('=', 2) }.transform_values(&:shellsplit)
LISTS = (FILE ? COMMANDS.keys : %w[linux linux-shared wasm esp32 cruby]).freeze
DEFAULTS = YAML.load_file(File.expand_path('../config/default.yml', __dir__))
SUPPORTS = File.expand_path('../../cruby/ractor_supports', __dir__)

def offenses(code, **policy)
  names = DEFAULTS.keys.grep(%r{/})
  shared = DEFAULTS['Ractor'].merge(policy.transform_keys(&:to_s))
  config = RuboCop::Config.new({ 'AllCops' => { 'TargetRubyVersion' => 3.4 }, 'Ractor' => shared,
                                 **names.to_h { |n| [n, DEFAULTS[n]] } }, "#{__dir__}/.rubocop.yml")
  source = RuboCop::ProcessedSource.new(code, 3.4, 'case.rb')
  raise "#{source.diagnostics.first&.message}: #{code}" unless source.valid_syntax?

  cops = names.map { |n| RuboCop::Cop::Ractor.const_get(n.split('/').last).new(config) }
  RuboCop::Cop::Team.new(cops, config, raise_error: true).investigate(source).offenses
end

LEVEL = { 'raise' => 'error', 'differ' => 'warning', 'stall' => 'warning', 'ok' => '-' }.freeze
bad = 0
ran = 0
rows = CASES.map do |c|
  LISTS.map do |list|
    found = offenses(c.code, Targets: [FILE ? File.expand_path(FILE) : list])
    said = found.map { |o| o.severity.name.to_s }.max_by { |s| %w[info warning error].index(s) } || '-'
    other = found.map { |o| o.cop_name.split('/').last }.uniq - [c.cop]
    note = other.empty? ? nil : "also #{other.join(' ')}"
    if (command = COMMANDS[list])
      ran += 1
      code = command.first.end_with?('ruby') && list == 'cruby' ? c.code.sub(/\A((?:#.*\n)*)/) { "#{$1}require #{SUPPORTS.inspect}\n" } : c.code
      was, line = Probe.new(command).outcome(RactorCapabilities::Behaviour.new(expect: c.good, probe: code))
      note = "it is #{was}: #{line}" unless LEVEL.fetch(was) == said
    end
    bad += 1 if note
    "#{said}#{" !! #{note}" if note}"
  end
end
puts format("%-32s #{'%-14s' * LISTS.size}", '', *LISTS)
CASES.zip(rows) { |c, row| puts format("%-32s #{'%-14s' * LISTS.size}", c.name, *row) }
puts "#{CASES.size} programs, #{ran} runs, #{bad} wrong"

# ---- the policy ----
check = lambda do |name, ok|
  puts "#{ok ? 'ok  ' : 'BAD '} #{name}"
  bad += 1 unless ok
end
directory = CASES.find { |c| c.name == 'directory' }.code
identity = CASES.find { |c| c.name == 'identity' }.code
level = ->(found) { found.map { |o| o.severity.name } }
all = offenses(directory, Targets: %w[linux cruby])
check.call('one offense for all environments, with their names', all.size == 1 && all[0].message.include?('linux') && all[0].message.include?('cruby'))
check.call('the worst level counts', level[offenses(identity, Targets: %w[cruby linux])] == [:warning])
check.call('a gem is held to more', level[offenses(identity, Targets: %w[linux], Package: 'gem')] == [:error])
check.call('one environment weighed otherwise', level[offenses(directory, Targets: [{ 'list' => 'linux', 'levels' => { 'raise' => 'warning' } }])] == [:warning])
check.call('rescued is no error', level[offenses("Ractor.new { begin; $a; rescue Ractor::Error; 1; end }\n")] == [:info])
check.call('a list that is not there', (offenses(directory, Targets: ['nowhere']) rescue $!).to_s.include?('nowhere'))
check.call('an unknown feature', level[offenses("Ractor.supports?(:sokcet)\n")] == [:warning])
check.call('many Ractors', level[offenses("500.times.map { Ractor.new { Ractor.receive } }\n", Targets: %w[linux])] == [:info] &&
                            offenses("500.times.map { Ractor.new { Ractor.receive } }\n", Targets: %w[linux-shared]).empty?)
exit(bad.zero?)
