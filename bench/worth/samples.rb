# Programs one might write, without Ractors and with them: samples.rb SAMPLE WAY   (bench/worth/run.rb runs them all)
if RUBY_ENGINE == "ruby"
  Warning[:experimental] = false
  Task = Thread
else
  require "ractor"
  require "ractor-socket"
end
require "json"
require "socket"
N = 4
sample, way, *rest = ARGV
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
START = now
def done(answer) = puts("#{((now - START) * 1000).round(1)} #{answer}")
def processes(n, *args) = (0...n).map { |i| IO.popen("#{ENV["ME"]} #{__FILE__} #{args.join(" ")} #{i}", "r") }.map { |io| io.read.tap { io.close } }

# --- logs: requests, errors and bytes for each path, from an access log with a JSON object in each line
module Logs
  PATH = "/tmp/worth-access.jsonl".freeze
  # The lines that begin in the k-th of n parts of the file
  def self.part(k, n)
    size = File.size(PATH)
    from = size * k / n
    to = size * (k + 1) / n
    File.open(PATH) do |f|
      if from > 0
        f.seek(from - 1)
        f.gets
      end
      sums = {}
      while f.pos < to && (line = f.gets)
        add(sums, line)
      end
      sums
    end
  end

  def self.add(sums, line)
    r = JSON.parse(line)
    s = (sums[r["path"]] ||= [0, 0, 0])
    s[0] += 1
    s[1] += 1 if r["status"] >= 500
    s[2] += r["bytes"]
  end

  def self.merge(all) = all.reduce { |a, b| b.each { |k, v| a[k] = a[k] ? a[k].zip(v).map(&:sum) : v }; a }
  def self.check(sums) = "#{sums.size} paths, #{sums.values.map(&:sum).sum}"
end

# --- fetch: 40 answers of another server, which takes 50 ms for each; each is parsed and summed up
module Fetch
  def self.get(port, i)
    s = TCPSocket.new("127.0.0.1", port)
    s.write("GET /#{i} HTTP/1.0\r\n\r\n")
    text = s.read
    s.close
    text.split("\r\n\r\n", 2)[1]
  end

  def self.digest(text, rounds) # the rounds stand for heavier work with the same answer
    sum = 0
    rounds.times { sum = JSON.parse(text)["rows"].map { |r| r["id"] }.sum }
    sum
  end
end

module Heavy
  def self.fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
end

case "#{sample} #{way}"
when "logs one" then done Logs.check(Logs.part(0, 1))
when "logs task" then done Logs.check(Logs.merge((0...N).map { |k| Task.new { Logs.part(k, N) } }.map { |t| t.join; t.value }))
when "logs ractor" then done Logs.check(Logs.merge((0...N).map { |k| Ractor.new(k) { |i| Logs.part(i, N) } }.map(&:value)))
when "logs ractor-lines" # the main Ractor reads and hands out the lines, one by one
  rs = (0...N).map { Ractor.new { s = {}; while (l = Ractor.receive); Logs.add(s, l); end; s } }
  i = 0
  File.open(Logs::PATH) { |f| while (l = f.gets); rs[i % N] << l; i += 1; end }
  done Logs.check(Logs.merge(rs.each { |r| r << nil }.map(&:value)))
when "logs ractor-bundles" # the same in bundles of 500 lines
  rs = (0...N).map { Ractor.new { s = {}; while (b = Ractor.receive); b.each { |l| Logs.add(s, l) }; end; s } }
  i = 0
  bundle = []
  File.open(Logs::PATH) do |f|
    while (l = f.gets)
      bundle << l
      next if bundle.size < 500

      rs[i % N].send(bundle, move: true)
      bundle = []
      i += 1
    end
  end
  rs[i % N] << bundle
  done Logs.check(Logs.merge(rs.each { |r| r << nil }.map(&:value)))
when "logs process" then done Logs.check(Logs.merge(processes(N, "logs", "part").map { |s| JSON.parse(s) }))
when "logs part" then puts JSON.generate(Logs.part(rest[0].to_i, N))

when "fetch one", "fetch task", "fetch ractor", "fetch process", "fetch part"
  port = rest[0].to_i
  rounds = rest[1].to_i
  answers = case way
  when "one" then (0...40).map { |i| Fetch.digest(Fetch.get(port, i), rounds) }
  when "task" then (0...40).map { |i| Task.new { Fetch.digest(Fetch.get(port, i), rounds) } }.map { |t| t.join; t.value }
  when "ractor" then (0...40).map { |i| Ractor.new(port, i, rounds) { |p, k, n| Fetch.digest(Fetch.get(p, k), n) } }.map(&:value)
  when "process" then processes(40, "fetch", "part", port, rounds).map(&:to_i)
  when "part" then [Fetch.digest(Fetch.get(port, rest[2].to_i), rounds)]
  end
  way == "part" ? puts(answers[0]) : done(answers.sum)

# --- beside: a clock that should tick every 10 ms while 3 reports are made. How late it was, and when all were ready
when "beside one", "beside task", "beside ractor"
  reports = case way
  when "one" then nil
  when "task" then (0...3).map { Task.new { Heavy.fib(31) } }
  when "ractor" then (0...3).map { Ractor.new { Heavy.fib(31) } }
  end
  late = []
  30.times do |i|
    due = START + (i + 1) * 0.01
    sleep [due - now, 0].max
    3.times { Heavy.fib(31) } if way == "one" && i == 0
    late << (now - due) * 1000
  end
  reports&.each(&:join)
  late.sort!
  done "ticks late by #{late[15].round(1)} ms in the middle, #{late[-1].round(1)} at worst"

# --- workers (task: they are not kept apart from each other): 200 that keep a state of their own and wait for something to do
when "workers one" then sleep 1; done 0
when "workers ractor"
  back = Ractor::Port.new
  rs = (0...200).map { |i| Ractor.new(i, back) { |n, port| state = { "id" => n, "seen" => [] }; while (m = Ractor.receive); state["seen"] << m; port << m; end } }
  rs.each { |r| r << 1 }
  200.times { back.receive }
  STDOUT.flush
  t = ((now - START) * 1000).round(1)
  sleep 1
  puts "#{t} 200"
when "workers task"
  boxes = (0...200).map { [] }
  got = 0
  ts = (0...200).map { |i| Task.new { state = { "id" => i, "seen" => [] }; sleep 0.001 while boxes[i].empty?; state["seen"] << boxes[i].shift; got += 1; sleep 1 } }
  boxes.each { |b| b << 1 }
  sleep 0.001 while got < 200
  t = ((now - START) * 1000).round(1)
  ts.each(&:join)
  puts "#{t} 200"
when "workers process"
  ios = (0...200).map { |i| IO.popen("#{ENV["ME"]} #{__FILE__} workers part #{i}", "r+") }
  ios.each { |io| io.puts "1"; io.flush }
  ios.each(&:gets)
  t = ((now - START) * 1000).round(1)
  sleep 1
  puts "#{t} 200"
  ios.each(&:close)
when "workers part"
  state = { "id" => rest[0], "seen" => [] }
  while (m = $stdin.gets); state["seen"] << m; STDOUT.puts m; STDOUT.flush; end

# --- heap: a program with much in memory makes many short-lived objects: does it help to do that in ONE Ractor?
when "heap one", "heap ractor", "heap small"
  live = (0...(way == "small" ? 1 : 1500)).map { |a| (0...1000).map { |i| "live #{i} of #{a} and so on" } }
  churn = Ractor.shareable_proc do
    n = 0
    600_000.times { |i| n += "garbage #{i} that is soon forgotten".size }
    n
  end
  t = now
  n = way == "ractor" ? Ractor.new(churn) { |c| c.call }.value : churn.call
  puts "#{((now - t) * 1000).round(1)} #{n} #{live.size > 0}"
end
