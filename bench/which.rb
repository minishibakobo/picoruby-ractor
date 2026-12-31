# Fiber, Task (Thread on CRuby) and Ractor beside each other: which.rb CASE WAY, one case a process. which_run.sh runs
# them all, which_table.rb reads what they wrote. The lines are "key value"; times are ms where the key says no other.
# WAY: one (nothing of these), fiber, task, thread (PicoRuby: its Thread, which is made of Tasks), ractor, and more.
CRUBY = RUBY_ENGINE == "ruby"
if CRUBY
  Warning[:experimental] = false
  Task = Thread
else
  require "ractor"
  require "ractor-sharing"
end
CASE_NAME, WAY = ARGV
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def out(key, value) = puts("#{key} #{value.is_a?(Float) ? value.round(4) : value}")
def ms = (t = now; yield; (now - t) * 1000)
def best(n = 3) = (1..n).map { ms { yield } }.min

module Work
  def self.spin(n)
    x = i = 0
    while i < n
      x += i & 7
      i += 1
    end
    x
  end
end
per_us = 200_000 / (best { Work.spin(200_000) } * 1000) # how many rounds take a microsecond here
rounds = ->(us) { (us * per_us).to_i }

def pss
  File.open("/proc/self/smaps_rollup") { |f| while (l = f.gets); return l.split[1].to_i if l.start_with?("Pss:"); end }
end
# n jobs, each in one of its own
def each_in_its_own(way, n, arg, &job)
  case way
  when "one" then (0...n).map { job.call(arg) }
  when "fiber" then (0...n).map { Fiber.new { job.call(arg) } }.map(&:resume)
  when "task" then (0...n).map { Task.new { job.call(arg) } }.map { |t| t.join; t.value }
  when "thread" then (0...n).map { Thread.new { job.call(arg) } }.map(&:value)
  when "ractor" then (0...n).map { Ractor.new(arg, &job) }.map(&:value)
  end
end

case CASE_NAME
when "create" # made, run and ended, one after the other
  n = 2000
  each_in_its_own(WAY, 1, 1) { |x| x }
  t = case WAY
  when "fiber" then best { n.times { Fiber.new { 1 }.resume } }
  when "task" then best { n.times { Task.new { 1 }.join } }
  when "thread" then best { n.times { Thread.new { 1 }.join } }
  when "ractor" then best { n.times { Ractor.new { 1 }.value } }
  end
  out "us", t * 1000 / n
when "switch" # there and back
  n = 20_000
  t = case WAY
  when "fiber"
    f = Fiber.new { loop { Fiber.yield 1 } }
    best { n.times { f.resume } }
  when "pass" # two that only give way
    best { a = Task.new { n.times { Task.pass } }; n.times { Task.pass }; a.join }
  when "task", "thread"
    a, b = Queue.new, Queue.new
    (WAY == "task" ? Task : Thread).new { while (x = a.pop); b << x; end }
    best { n.times { a << 1; b.pop } }
  when "ractor"
    port = Ractor::Port.new
    r = Ractor.new { while (p = Ractor.receive); p << 1; end }
    best { n.times { r << port; port.receive } }
  when "ractors" # two Ractors with each other: where they share a VM, or not
    t = nil
    done = Ractor::Port.new
    a = Ractor.new(done, n) { |d, k| m = Ractor.receive; k.times { m << 1; Ractor.receive }; d << 1 }
    b = Ractor.new(a) { |x| while Ractor.receive; x << 1; end }
    ms { a << b; done.receive }
  end
  out "us", t * 1000 / n
when "memory" # a thousand that wait
  n = 1000
  each_in_its_own(WAY, 1, 1) { |x| x }
  GC.start
  before = pss
  keep = case WAY
  when "fiber" then (0...n).map { f = Fiber.new { Fiber.yield 1; 2 }; f.resume; f }
  when "task", "thread"
    q = Queue.new
    l = (0...n).map { (WAY == "task" ? Task : Thread).new { q.pop } }
    sleep 0.3
    l
  when "ractor"
    port = Ractor::Port.new
    l = (0...n).map { Ractor.new { while (p = Ractor.receive); p << 1; end } }
    l.each { |r| r << port; port.receive }
    l
  end
  GC.start
  out "kb_each", (pss - before) / n.to_f
  out "kb_all", pss
  keep.size

when "wait" # 40 that wait for 50 ms and then compute
  each_in_its_own(WAY, 1, 1) { |x| x }
  [0, 100, 300, 1000, 3000, 10_000].each do |us|
    next if WAY == "one" && us > 1000 # it only adds up
    out "#{us}us", ms { each_in_its_own(WAY, 40, rounds[us]) { |n| sleep 0.05; Work.spin(n) } }
  end
when "compute" # one for each job
  each_in_its_own(WAY, 1, 1) { |x| x }
  [3, 10, 30, 100, 300, 1000, 10_000].each do |us|
    jobs = us > 1000 ? 40 : 400
    out "#{us}us", best { each_in_its_own(WAY, jobs, rounds[us]) { |n| Work.spin(n) } }
  end
when "workers" # four that take jobs, a message each
  [3, 10, 30, 100, 300, 1000, 10_000].each do |us|
    jobs = us > 1000 ? 40 : 400
    n = rounds[us]
    t = case WAY
    when "one" then best { jobs.times { Work.spin(n) } }
    when "fiber"
      w = (0...4).map { Fiber.new { |m| loop { m = Fiber.yield(Work.spin(m)) } } }
      best { jobs.times { |i| w[i & 3].resume(n) } }
    when "task", "thread"
      a, b = Queue.new, Queue.new
      4.times { (WAY == "task" ? Task : Thread).new { while (m = a.pop); b << Work.spin(m); end } }
      best { jobs.times { a << n }; jobs.times { b.pop } }
    when "ractor"
      port = Ractor::Port.new
      w = (0...4).map { Ractor.new(port) { |p| while (m = Ractor.receive); p << Work.spin(m); end } }
      best { jobs.times { |i| w[i & 3] << n }; jobs.times { port.receive } }
    end
    out "#{us}us", t
  end

when "beside" # a clock that is to tick every 10 ms while three compute for 300 ms each
  slice = rounds[1000]
  late = []
  start = now
  others = case WAY
  when "fiber" then (0...3).map { Fiber.new { 300.times { Work.spin(slice); Fiber.yield true }; false } }
  when "task" then (0...3).map { Task.new { 300.times { Work.spin(slice) } } }
  when "thread" then (0...3).map { Thread.new { 300.times { Work.spin(slice) } } }
  when "ractor" then (0...3).map { Ractor.new(slice) { |n| 300.times { Work.spin(n) } } }
  else []
  end
  60.times do |i|
    due = start + (i + 1) * 0.01
    if WAY == "fiber" # who computes has to give way by itself, and somebody has to go round
      while now < due && (f = others.shift)
        others << f if f.resume
      end
    end
    left = due - now
    sleep left if left > 0
    3.times { 300.times { Work.spin(slice) } } if WAY == "one" && i == 0
    late << (now - due) * 1000
  end
  while WAY == "fiber" && (f = others.shift)
    others << f if f.resume
  end
  others.each(&:join) unless WAY == "fiber"
  all = (now - start) * 1000
  late.sort!
  out "late_middle", late[30]
  out "late_worst", late[-1]
  out "all_done", all

when "count" # four that count in one table, 2000 times each, with work between
  [0, 10, 100, 1000].each do |us|
    each, n = us > 100 ? 100 : 1000, rounds[us]
    t = case WAY
    when "one" then ms { h = Hash.new(0); (4 * each).times { |i| Work.spin(n); h[i % 50] += 1 } }
    when "fiber" # nobody else runs between the read and the write
      ms { h = Hash.new(0); (0...4).map { Fiber.new { each.times { |i| Work.spin(n); h[i % 50] += 1 } } }.each(&:resume) }
    when "task", "thread"
      ms do
        h, lock = Hash.new(0), Mutex.new
        (0...4).map { (WAY == "task" ? Task : Thread).new { each.times { |i| Work.spin(n); lock.synchronize { h[i % 50] += 1 } } } }.each(&:join)
        raise "lost" if h.values.sum != 4 * each
      end
    when "ractor" # one owns the table
      ms do
        owner = Ractor.new { h = Hash.new(0); while (k = Ractor.receive); h[k] += 1; end; h.values.sum }
        (0...4).map { Ractor.new(owner, each, n) { |o, e, m| e.times { |i| Work.spin(m); o << i % 50 } } }.each(&:join)
        owner << nil
        raise "lost" if owner.value != 4 * each
      end
    when "ractor-lock" # picoruby-ractor-sharing
      ms do
        h = Ractor::KeyLockHash.new
        (0...4).map { Ractor.new(h, each, n) { |t, e, m| e.times { |i| Work.spin(m); t.increment(i % 50) } } }.each(&:join)
        raise "lost" if (0...50).sum { |k| h[k] } != 4 * each
      end
    when "ractor-own" # each counts for itself, and the sums are added up
      ms do
        all = (0...4).map { Ractor.new(each, n) { |e, m| h = Hash.new(0); e.times { |i| Work.spin(m); h[i % 50] += 1 }; h } }.map(&:value)
        raise "lost" if all.sum { |h| h.values.sum } != 4 * each
      end
    end
    out "#{us}us", t * 1000 / (4 * each) # us for each of the counts
  end

when "hand" # something big to another and an Integer back, in us
  things = { "1kb" => "x" * 1024, "100kb" => "x" * 102_400, "1mb" => "x" * 1_048_576,
             "100rows" => (1..100).map { |i| { "id" => i, "name" => "name #{i}" } },
             "10000rows" => (1..10_000).map { |i| { "id" => i, "name" => "name #{i}" } } }
  things.each do |name, thing|
    times = name == "10000rows" ? 10 : 200
    t = case WAY
    when "one" then best { times.times { thing.size } }
    when "fiber"
      f = Fiber.new { |x| loop { x = Fiber.yield(x.size) } }
      best { times.times { f.resume(thing) } }
    when "task", "thread"
      a, b = Queue.new, Queue.new
      (WAY == "task" ? Task : Thread).new { while (x = a.pop); b << x.size; end }
      best { times.times { a << thing; b.pop } }
    when "ractor", "ractor-move"
      next if WAY == "ractor-move" && !thing.is_a?(String)
      port = Ractor::Port.new
      r = Ractor.new(port) { |p| while (x = Ractor.receive); p << x.size; end }
      if WAY == "ractor"
        best { times.times { r << thing; port.receive } }
      else
        (1..3).map { l = (0...times).map { "x" * thing.size }; ms { l.each { |s| r.send(s, move: true); port.receive } } }.min
      end
    end
    out name, t * 1000 / times
  end

when "stream" # taken one at a time: who makes an item computes for so long, and so does who takes it. us for each
  [0, 10, 100, 1000].each do |us|
    items, n = { 0 => 10_000, 10 => 4000, 100 => 1000, 1000 => 200 }[us], rounds[us]
    t = case WAY
    when "one" then ms { items.times { |i| Work.spin(n); Work.spin(n) } }
    when "fiber" then ms { f = Fiber.new { items.times { |i| Work.spin(n); Fiber.yield i }; nil }; Work.spin(n) while f.resume }
    when "enumerator"
      ms { e = Enumerator.new { |y| items.times { |i| Work.spin(n); y << i } }; items.times { e.next; Work.spin(n) } }
    when "task", "thread"
      ms do
        q = CRUBY ? SizedQueue.new(16) : Queue.new
        (WAY == "task" ? Task : Thread).new { items.times { |i| Work.spin(n); q << i }; q << nil }
        Work.spin(n) while q.pop
      end
    when "ractor"
      ms do
        port = Ractor::Port.new
        Ractor.new(port, items, n) { |p, k, m| k.times { |i| Work.spin(m); p << i }; p << nil }
        Work.spin(n) while port.receive
      end
    end
    out "#{us}us", t * 1000 / items
  end
end
$stdout.flush
exit! 0
