# compare.rb PROBES CRUBY PICORUBY [CACHE]: every probe in a process of its own on both, and the differences
require 'open3'; require 'json'
f, cr, pi, cache = ARGV
names = File.readlines(f).filter_map { _1[/^pr\("([^"]+)"\)/, 1] }
one = lambda do |cmd, n|
  o = ''
  Open3.popen2(cmd, f, n, err: '/dev/null', pgroup: true) do |i, so, th|
    i.close; r = Thread.new { so.read }
    st = th.join((ENV['COMPAT_LIMIT'] || 15).to_i) ? th.value : (Process.kill(:KILL, -th.pid); :timeout)
    o = r.value; o = "#{o.chomp} (#{st == :timeout ? st : st.termsig ? "signal #{st.termsig}" : "exit #{st.exitstatus}"})" unless st != :timeout && st.success?
  end
  o.force_encoding('UTF-8').chomp.sub(/\A.*? => /, '')
end
old = cache && File.exist?(cache) ? JSON.parse(File.read(cache)) : {}
q = names.dup; res = {}; m = Mutex.new
4.times.map { Thread.new { while (n = m.synchronize { q.shift }); a = old[n] || one[cr, n]; b = one[pi, n]; m.synchronize { res[n] = [a, b] }; end } }.each(&:join)
File.write(cache, JSON.pretty_generate(res.transform_values(&:first))) if cache
d = names.reject { res[_1][0] == res[_1][1] }
d.each { |n| puts "#{n}\n   C #{res[n][0]}\n   P #{res[n][1]}" }
puts "same #{names.size - d.size} of #{names.size}"
