# A map over a list with a few Ractors, that hands out the items in bundles: worth it from jobs of about 3 us on,
# where a message for each item needs 30 us.   05_parallel_map.rb [measure]
require "ractor"

module Parallel
  # The block has to be shareable: it gets one item. The bundles are so many that slow ones even out.
  def self.map(list, ractors: 4, bundles: ractors * 4, &block)
    work = Ractor.shareable_proc(&block)
    back = Ractor::Port.new
    size = [(list.size + bundles - 1) / bundles, 1].max
    parts = list.each_slice(size).to_a
    todo = parts.each_with_index.to_a
    crew = (0...[ractors, parts.size].min).map do
      Ractor.new(work, back) do |w, port|
        while (job = Ractor.receive)
          port << [Ractor.current, job[1], job[0].map { |x| w.call(x) }]
        end
      end
    end
    crew.each { |r| r << todo.shift }
    parts.size.times do
      ractor, at, answers = back.receive
      parts[at] = answers
      ractor << todo.shift # nil ends it
    end
    parts.flatten(1)
  end
end

SQUARES = Parallel.map((1..10).to_a) { |n| n * n }
p SQUARES # => [1, 4, 9, 16, 25, 36, 49, 64, 81, 100]

if ARGV[0] == "measure"
  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def best = (1..5).map { t = now; yield; now - t }.min
  list = (0...20_000).to_a
  [["about 0.5 us", 5], ["about 3 us", 50], ["about 10 us", 180], ["about 50 us", 900]].each do |name, rounds|
    few = list.first(rounds > 500 ? 4000 : 20_000)
    pairs = few.map { |i| [i, rounds] }
    a = b = nil
    one = best { a = pairs.map { |i, k| x = i; k.times { |j| x += j }; x } }
    four = best { b = Parallel.map(pairs) { |i, k| x = i; k.times { |j| x += j }; x } }
    puts "#{few.size} jobs of #{(one / few.size * 1e6).round(1)} us: #{(one * 1000).round(1)} -> #{(four * 1000).round(1)} ms, #{(one / four).round(2)} times#{" WRONG" if a != b}"
  end
end
