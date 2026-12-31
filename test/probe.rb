# Runs a small program on some Ruby, and says how it ended
require 'open3'
require 'tmpdir'
require_relative '../gems/picoruby-ractor/capabilities/behaviours'

class Probe
  LIMIT = 4 # seconds, after which a program is held to stall

  # command: what runs a Ruby program, as ["picoruby"]
  def initialize(command)
    @command = command.map { |word| File.file?(word) ? File.expand_path(word) : word } # it runs in another directory
  end

  # [the last line it printed, whether it did not end]
  def run(code)
    Dir.mktmpdir do |dir|
      head = code[/\A(?:#.*\n)*/] # a magic comment has to stay at the top
      body = "require 'ractor' unless RUBY_ENGINE == 'ruby'\nbegin\n#{code.delete_prefix(head)}\nrescue Exception => e\n" \
             "  e = e.cause while e.cause\n  puts \"raised \#{e.class}: \#{e.message}\"\nend\n"
      File.write("#{dir}/probe.rb", head + body)
      out, _, status = Open3.capture3('timeout', LIMIT.to_s, *@command, "#{dir}/probe.rb", chdir: dir)
      late = status.exitstatus == 124
      [out.lines.last&.chomp || (late ? '' : "nothing printed, #{status}"), late]
    end
  end

  # [outcome, the line]
  def outcome(behaviour)
    line, late = run(behaviour.probe)
    return ['raise', line] if line.start_with?('raised ')
    return ['stall', line] if late && line != behaviour.expect

    [line == behaviour.expect ? 'ok' : 'differ', line]
  end
end
