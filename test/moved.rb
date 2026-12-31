# ruby test/moved.rb PICORUBY [RECEIVER ...]
#
# Hands moved objects to the methods of the builtin classes (test/moved_probe.rb; all of them when none is named) and
# fails when a method took one for an empty object, or when the program crashed or did not come to its end. A build with
# g.ractor moved: :fast takes them for empty in many places: there only the crashes count.
require 'tmpdir'
me = __dir__
pico, *wanted = ARGV
pico = File.expand_path(pico)
dir = Dir.mktmpdir # some of the methods write files
at_exit { FileUtils.rm_rf(dir) }
wanted = `#{pico} #{me}/moved_probe.rb`.lines.map(&:chomp) if wanted.empty?
checked = IO.popen([pico, '-e', 'require "ractor"; p Ractor.supports?(:checked_moves)'], &:read).include?('true')
jobs = Queue.new
wanted.product(%w[string long array hash]).each { |job| jobs << job }
jobs.close
tried, taken, broken = 0, [], []
lock = Mutex.new

3.times.map do
  Thread.new do
    while (what, kind = jobs.pop)
      from = 0
      loop do
        io = IO.popen([pico, "#{me}/moved_probe.rb", what, kind, from.to_s, { in: File::NULL, err: File::NULL, chdir: dir }])
        limit = Thread.new { sleep 60; Process.kill(:KILL, io.pid) rescue nil }
        text = io.read.b.force_encoding('UTF-8').scrub
        limit.kill
        io.close
        at = text.scan(/^@(\d+)$/).flatten.map(&:to_i)
        lock.synchronize do
          tried += at.size
          taken.concat(text.lines.grep(/^TAKEN/))
        end
        break if text.end_with?("end\n")

        lock.synchronize { broken << "BROKE #{what}, a moved #{kind}, at call #{at.last || from}: #{$?}" }
        break if at.empty?

        from = at.last + 1
      end
    end
  end
end.each(&:join)

puts taken.first(20) if checked
puts broken, "#{tried} calls, #{taken.size} took it for an empty one#{' (moved: :fast)' unless checked}, #{broken.size} broke"
exit(broken.empty? && tried > 0 && (taken.empty? || !checked))
