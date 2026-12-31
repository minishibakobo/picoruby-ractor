# Many Ractors in one process. The same file runs on CRuby and on PicoRuby (Linux: it reads /proc).
# Run one case a process: compare.rb does.
#
#   many.rb idle            what the process takes with no Ractor
#   many.rb wait N          N Ractors that wait: memory, the time to make them and to end them
#   many.rb jobs N M        N workers wait for work, the main Ractor hands out M short jobs
#   many.rb busy N B        N waiting Ractors answer one after the other while B others compute without end
#   many.rb fair N B        how much longer B computing Ractors take while the main one asks N others without pause
#   many.rb spawn N         new + value, one after the other
#   many.rb trip N          one Integer there and back
begin
  require 'ractor'
rescue LoadError
end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
def out(key, value) = puts("#{key} #{value}")
def us(sec, n = 1) = (sec / n * 10_000_000).round / 10.0

def proc_kb(file, key)
  File.open("/proc/self/#{file}") do |f|
    while (line = f.gets)
      return line.split[1].to_i if line.start_with?("#{key}:")
    end
  end
  nil
end

def memory(at)
  out "#{at}_pss_kb", proc_kb('smaps_rollup', 'Pss')
  out "#{at}_rss_kb", proc_kb('smaps_rollup', 'Rss')
  out "#{at}_threads", proc_kb('status', 'Threads')
  out "#{at}_virtual_kb", proc_kb('status', 'VmSize')
end

def echoes(n)
  rs = []
  begin
    n.times { rs << Ractor.new { while (port = Ractor.receive); port.send(1); end } }
  rescue Exception => e
    out 'made', rs.size
    out 'error', "#{e.class}:#{e.message}".tr(' ', '_')
    $stdout.flush
    exit! 3
  end
  rs
end

def answer(r, port)
  r.send(port)
  port.receive
end

def quantiles(name, a)
  a = a.sort
  out "#{name}_p50_us", us(a[a.size / 2])
  out "#{name}_p99_us", us(a[a.size * 99 / 100])
  out "#{name}_max_us", us(a[-1])
end

what = ARGV[0]
n = ARGV[1].to_i
m = ARGV[2].to_i
port = Ractor::Port.new

case what
when 'idle'
  memory 'idle'
when 'wait'
  Ractor.new { 1 }.value # what the first one brings in is not the N's
  sleep 0.1
  GC.start
  memory 'before'
  t = now
  rs = echoes(n)
  out 'new_us', us(now - t, n)
  rs.each { |r| answer(r, port) } # each has run, and waits again
  out 'ready_us', us(now - t, n)
  sleep 0.2
  memory 'waiting'
  t = now
  rs.each { |r| r.send(nil) }
  rs.each { |r| r.join }
  out 'end_us', us(now - t, n)
  rs = nil
  GC.start
  sleep 0.3
  memory 'after'
when 'jobs'
  rs = n.times.map do
    Ractor.new(port) do |done|
      while (job = Ractor.receive)
        done.send(fib(job))
      end
    end
  end
  rs.each { |r| r.send(1) }
  n.times { port.receive }
  t = now
  m.times { |i| rs[i % n].send(12) }
  m.times { port.receive }
  out 'jobs_per_s', (m / (now - t)).round
  out 'peak_rss_kb', proc_kb('status', 'VmHWM')
  t = now
  m.times { fib(12) }
  out 'alone_per_s', (m / (now - t)).round
when 'busy'
  rs = echoes(n)
  rs.each { |r| answer(r, port) }
  m.times { Ractor.new { loop { fib(15) } } }
  sleep 0.3
  took = []
  t_end = now + 3
  while now < t_end && took.size < 100_000 # an Array of mruby holds 131072
    r = rs[took.size % n]
    t = now
    answer(r, port)
    took << now - t
  end
  out 'answers', took.size
  quantiles 'answer', took
when 'fair'
  rs = echoes(n)
  rs.each { |r| answer(r, port) }
  work = -> { m.times.map { Ractor.new { fib(27) } } }
  work.call.each { |r| r.value }
  t = now
  work.call.each { |r| r.value }
  out 'alone_ms', us(now - t) / 1000
  t = now
  busy = work.call
  asked = 0
  while busy.any? { |r| r.alive? }
    100.times { |i| answer(rs[i % n], port) }
    asked += 100
  end
  out 'asked_ms', us(now - t) / 1000
  out 'answers_per_ms', asked / ((now - t) * 1000)
when 'spawn'
  Ractor.new { 1 }.value
  t = now
  n.times { Ractor.new { 1 }.value }
  out 'spawn_us', us(now - t, n)
when 'trip'
  r = echoes(1)[0]
  500.times { answer(r, port) }
  took = []
  n.times { t = now; answer(r, port); took << now - t }
  quantiles 'trip', took
  s = 'x' * 100_000
  sink = Ractor.new { while (x = Ractor.receive).is_a?(String); end; x.send(1) }
  t = now
  300.times { sink.send(s) }
  sink.send(port)
  port.receive
  out 'copy_100kb_us', us(now - t, 300)
end
$stdout.flush
exit! 0
