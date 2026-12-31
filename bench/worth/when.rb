# From what size on is a Ractor worth it? The same jobs one after the other, and with 4 Ractors: when.rb
require "ractor" unless RUBY_ENGINE == "ruby"
Warning[:experimental] = false if RUBY_ENGINE == "ruby"
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def best(n = 3) = (1..n).map { t = now; yield; now - t }.min

module Job
  def self.work(n)
    x = i = 0
    while i < n
      x += i & 7
      i += 1
    end
    x
  end
end

per_us = 1.0 / (best { Job.work(1_000_000) } * 1_000_000 / 1_000_000)
puts "1. how heavy a job has to be. 4 Ractors that take jobs; times faster than one after the other"
puts "job us | a message each | in 40 messages | a new Ractor each"
[1, 3, 10, 30, 100, 300, 1000, 10_000].each do |us|
  n = [us * per_us, 1].max.to_i
  jobs = [[400_000 / us, 4000].min, 40].max
  one = best { jobs.times { Job.work(n) } }
  pool = (1..4).map { Ractor.new { while (m = Ractor.receive); port, count, size = m; count.times { Job.work(size) }; port << count; end } }
  port = Ractor::Port.new
  each = best do
    jobs.times { |i| pool[i & 3] << [port, 1, n] }
    jobs.times { port.receive }
  end
  packs = best do
    40.times { |i| pool[i & 3] << [port, jobs / 40, n] }
    40.times { port.receive }
  end
  few = [jobs, 400].min
  some = best { few.times { Job.work(n) } }
  fresh = best { (1..few).map { Ractor.new(n) { |k| Job.work(k) } }.each(&:value) }
  pool.each { |r| r << nil }.each(&:join)
  puts "%6d | %.2f | %.2f | %.2f" % [us, one / each, one / packs, some / fresh]
end

puts "2. what it costs to hand over data, there only, in us (the answer is an Integer)"
sink = Ractor.new { while (m = Ractor.receive); m[0] << m[1].size; end }
port = Ractor::Port.new
trip = ->(v, move = false) { sink.send([port, v], move: move); port.receive }
[1, 10, 100, 1000].each do |kb|
  s = "x" * (kb * 1024)
  strs = (1..60).map { "x" * (kb * 1024) }
  puts "a String of #{kb} KB: copied #{(best(20) { trip.call(s) } * 1e6).round}, moved #{(best(20) { trip.call(strs.pop, true) } * 1e6).round}"
end
[10, 100, 1000, 10_000].each do |n|
  rows = (1..n).map { |i| { "id" => i, "name" => "name #{i}" } }
  puts "an Array of #{n} small Hashes: #{(best(10) { trip.call(rows) } * 1e6).round}"
end
sink << nil

puts "3. how many. 16 jobs of 20 ms, times faster"
n = (20_000 * per_us).to_i
one = best { 16.times { Job.work(n) } }
[1, 2, 3, 4, 8, 16].each do |k|
  t = best { (0...k).map { |a| Ractor.new(n, 16 / k + (a < 16 % k ? 1 : 0)) { |m, c| c.times { Job.work(m) } } }.each(&:join) }
  puts "#{k} Ractors: %.2f" % (one / t)
end
