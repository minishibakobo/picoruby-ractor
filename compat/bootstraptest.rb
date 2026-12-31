# bootstraptest.rb TEST_RACTOR_RB CRUBY PICORUBY OUT_JSON: runs CRuby's bootstraptest/test_ractor.rb on both
require 'open3'; require 'timeout'; require 'json'; require 'tmpdir'
BT, CR, PR, OUT = ARGV
CASES = []
SRC = File.read(BT).lines
def title(line) = (i = line - 2; t = []; (t.unshift(SRC[i][2..].chomp); i -= 1) while i >= 0 && SRC[i].start_with?('#'); t.join(' '))
def add(kind, exp, src, **)  = CASES << [kind, exp, src, caller_locations(2,1)[0].lineno]
def assert_equal(e, s, *a, **k) = add(:eq, e, s)
def assert_match(e, s, *a, **k) = add(:match, e, s)
def assert_normal_exit(s, *a, **k) = add(:exit, nil, s)
def assert_check(s, *a, **k) = add(:exit, nil, s)
def assert_finish(sec, s, *a, **k) = add(:exit, nil, s)
def assert_fail(e, s=nil, *a, **k) = nil
def yjit_enabled? = false
def rjit_enabled? = false
def zjit_enabled? = false
load BT
def run(cmd, src, kind, i)
  f = "#{Dir.tmpdir}/bt#{$$}_#{i}_#{File.basename(cmd)}.rb"
  File.write(f, kind == :exit ? src : "print(begin\n#{src}\nend)")
  o = e = +''; st = nil
  Open3.popen3(cmd, f, pgroup: true) do |si, so, se, th|
    si.close
    r1 = Thread.new { so.read }; r2 = Thread.new { se.read }
    if th.join((ENV['COMPAT_LIMIT'] || 20).to_i) then st = th.value else (Process.kill(:KILL, -th.pid) rescue nil); st = :timeout end
    o = r1.value; e = r2.value
  end
  [o.force_encoding('UTF-8').scrub, e.force_encoding('UTF-8').scrub, st]
ensure
  File.delete(f) if f
end
ok = ->(k, exp, (o, e, st)) { st != :timeout && !st.signaled? && case k when :eq then o == exp when :match then exp.match?(o) else st.success? end }
q = CASES.each_with_index.to_a; res = Array.new(q.size); m = Mutex.new
4.times.map { Thread.new { while (c = m.synchronize { q.shift })
  (k, exp, s, l), i = c
  a = run(CR, s, k, i); b = run(PR, s, k, i)
  res[i] = {line: l, title: title(l), cr: ok[k, exp, a], pr: ok[k, exp, b], exp: exp.to_s, out: b[0][0, 300], err: b[1][0, 400], st: b[2].to_s, src: s, crout: a[0][0,200]}
end } }.each(&:join)
File.write(OUT, JSON.pretty_generate(res))
puts "cases #{res.size}, CRuby ok #{res.count { _1[:cr] }}, ours ok #{res.count { _1[:pr] }}, ok in CRuby but not ours #{res.count { _1[:cr] && !_1[:pr] }}"
