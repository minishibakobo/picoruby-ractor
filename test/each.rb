# Runs each test of the gems in a process of its own, on any PicoRuby that a command starts; for wasm, where
# picoruby-picotest-parallel can not start processes. A test that hangs or crashes is one failure of these.
#   ruby test/each.rb [-j JOBS] [-t SECONDS] [-n NAME] COMMAND ...
#   ruby test/each.rb node test/wasm.mjs .../build/picoruby-wasm-test/bin/picoruby.js
require 'json'
require 'open3'
require 'timeout'
require 'tmpdir'
require_relative 'report'

jobs, limit, only = 3, 60, nil
while ARGV[0]&.start_with?('-')
  case ARGV.shift
  when '-j' then jobs = ARGV.shift.to_i
  when '-t' then limit = ARGV.shift.to_i
  when '-n' then only = Regexp.new(ARGV.shift)
  end
end

web = Dir.mktmpdir do |dir|
  File.write("#{dir}/web.rb", 'puts "WEB" if Object.const_defined?(:Picobrick)')
  Open3.capture2e(*ARGV, "#{dir}/web.rb")[0].include?('WEB')
end
work = Queue.new
Dir[File.join(__dir__, '../{gems,examples}/*/test/*_test.rb')].sort.each do |file|
  next if !web && WEB_GEMS.any? { |gem| file.include?("/#{gem}/") }
  source = File.read(file, encoding: 'UTF-8')
  klass = source[/^class (\w+)/, 1]
  source.scan(/^  def (test_\w+)/) { |(name)| work << [source, klass, name] if only.nil? || name =~ only }
end
work.close
helper = File.read("#{__dir__}/helper.rb")
results = Hash.new do |h, klass|
  h[klass] = { 'tests' => 0, 'success_count' => 0, 'failures' => [], 'exceptions' => [], 'skipped' => [], 'crashes' => [] }
end
lock = Mutex.new
# What the sanitizers say, also in a test that passes. Two functions are known to touch without a lock what the thread of
# a VM uses: the timer of mruby-task, and host_signal of src/guest.c, which does the same. A race between any other two
# is new.
KNOWN = /^    #\d+ (mrb_tick|host_signal) /
# Any eval("...") in a method or a block makes PicoRuby's compiler copy the 0 bytes of the name of a local variable without one,
# from or to NULL. It happens without this gem too, and nothing is read or written.
EMPTY_NAME = %r{mruby-compiler/(src/compile|vendor/prism/src/prism)\.c:\d+:\d+: runtime error: null pointer passed as argument [12], which is declared to never be null$}
def reports(out)
  races = out.scan(/^WARNING: ThreadSanitizer: (.*?) \(pid.*?\n(.*?)^SUMMARY: \w+: (.*?)$/m).map do |kind, text, line|
    sides = text.scan(/^  (?:Previous )?(?:\[failed|(?:atomic )?(?:write|read|Write|Read|Atomic write|Atomic read) of size).*?\n((?:    #\d+ .*\n)*)/).flatten
    ours = sides.map { |stack| stack[/^    #\d+ (?!mem|pthread_|__)(\S+)/, 1] || '?' }
    [kind == 'data race' && sides.any?(KNOWN), "#{line} | #{ours.join(' with ')}"]
  end
  races + out.scan(/^SUMMARY: (?:Address|UndefinedBehavior)Sanitizer: .*|^.*: runtime error: .*/).map { |line| [line.match?(EMPTY_NAME), line] }
end
told = Hash.new { |h, line| h[line] = [] }

Dir.mktmpdir do |dir|
  jobs.times.map do |j|
    Thread.new do
      while (source, klass, name = work.pop)
        path = File.join(dir, "#{j}.rb")
        File.write(path, <<~RUBY)
          require 'ractor'; require 'ractor-sharing'; require 'ractor-active-object'; require 'ractor-pipeline'
          require 'msgpack'; require 'picotest'; require 'json'
          #{helper}
          #{source}
          t = #{klass}.new
          t.current_test = '#{name}'
          begin
            t.setup
            t.#{name}
          rescue Picotest::Skip => e
            t.report_skip({ method: '#{name}', reason: e.message })
          rescue => e
            t.report_exception({ method: '#{name}', raise_message: "\#{e.class}: \#{e.message}" })
          ensure
            t.finish_test
          end
          puts "", "RESULT " + JSON.generate(t.result)
        RUBY
        out = +''
        status = Open3.popen2e(*ARGV, path, pgroup: true) do |i, o, t|
          i.close
          Timeout.timeout(limit) { out << o.read; t.value }
        rescue Timeout::Error
          Process.kill(:KILL, -t.pid)
          :hang
        end
        r = out.force_encoding('UTF-8').scrub[/^RESULT (.*)$/, 1]&.then { |s| JSON.parse(s) rescue nil }
        lock.synchronize do
          reports(out).each { |known, line| told[[known, line.sub(/0x\h+/, '0x')]] |= [name] }
          sum = results[klass]
          if r && status != :hang && status.success?
            r.each { |key, value| sum[key] += value if sum.key?(key) }
          else
            last = out.force_encoding('UTF-8').scrub.lines.last(6).join
            sum['crashes'] << "#{name} #{status == :hang ? 'hangs' : 'crashed'}\n#{last}"
          end
        end
      end
    end
  end.each(&:join)
end
code = report(results, web)
told.sort_by { |(known, line), _| [known ? 0 : 1, line] }.each do |(known, line), names|
  puts "#{known ? 'known' : 'NEW'}: #{line} (#{names.size} tests, as #{names.first})"
end
exit told.keys.all?(&:first) ? code : 1
