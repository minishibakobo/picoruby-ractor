# What it costs to hand frozen contents to Ractors and to read them there. PicoRuby and CRuby.   share.rb
require "ractor" unless RUBY_ENGINE == "ruby"
Warning[:experimental] = false if RUBY_ENGINE == "ruby"
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def best(n) = (1..n).map { t = now; yield; now - t }.min * 1_000_000
def us(x) = x < 100 ? (x * 100).round / 100.0 : x.round
def pss = (GC.start; File.read("/proc/self/smaps_rollup").split("\n").find { |l| l.start_with?("Pss:") }.split(" ")[1].to_i)

def table(n) = Hash[(0...n).map { |i| ["item#{i}", { "id" => i, "name" => "Product number #{i}", "price" => i * 1.5, "tags" => ["new", "tag#{i % 50}"] }] }]

# where there is no Ractor::Table, the frozen Hash does what it is for
TABLES = !Ractor.const_defined?(:Table)

t = table(20_000)
once = now
Ractor.make_shareable(t)
puts "make_shareable, table of 20000 rows: #{us((now - once) * 1_000_000)} us"
back = Ractor::Port.new
sink = Ractor.new(back) { |port| loop { v = Ractor.receive; port << v.size } }
puts "send it and use it, first: #{us(best(1) { sink << t; back.receive })} us, later: #{us(best(5) { sink << t; back.receive })} us"
[100, 1_000, 10_000, 100_000, 1_000_000].each do |n|
  s = Ractor.make_shareable("x" * n)
  puts "send a frozen String of #{n} bytes: #{us(best(20) { sink << s; back.receive })} us"
end
[1, 10, 100, 1000].each do |n|
  rows = Ractor.make_shareable(table(n))
  puts "send a frozen table of #{n} rows: #{us(best(20) { sink << rows; back.receive })} us"
end

before = pss
holders = (1..8).map { Ractor.new(t) { |h| Ractor.main.send(h.size); Ractor.receive; h.size } }
8.times { Ractor.receive }
puts "8 Ractors that hold the table: #{pss - before} KB more"
holders.each { |r| r << 1 }.each(&:value)

look = proc do |h|
  n = 0
  i = 0
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  while i < 300_000
    n += h["item#{i % 20_000}"]["id"]
    i += 1
  end
  Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
end
puts "300000 look-ups in the main Ractor: #{(look.call(t) * 1000).round} ms, before it was shareable: #{(look.call(table(20_000)) * 1000).round} ms"
[1, 3].each do |k|
  times = (1..k).map do
    Ractor.new(t) do |h|
      n = 0
      i = 0
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      while i < 300_000
        n += h["item#{i % 20_000}"]["id"]
        i += 1
      end
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    end
  end.map(&:value)
  puts "the same in #{k} Ractors at once: #{(times.max * 1000).round} ms"
end

unless TABLES
  puts "--- Ractor::Table"
  plain = table(20_000)
  once = now
  t = Ractor::Table.new(plain)
  puts "make a table of 20000 rows: #{us((now - once) * 1_000_000)} us"
  puts "send it and use it, first: #{us(best(1) { sink << t; back.receive })} us, later: #{us(best(5) { sink << t; back.receive })} us"
  [1, 10, 100, 1000].each do |n|
    rows = Ractor::Table.new(table(n))
    puts "send a table of #{n} rows: #{us(best(20) { sink << rows; back.receive })} us"
  end
  before = pss
  holders = (1..8).map { Ractor.new(t) { |h| Ractor.main.send(h.size); Ractor.receive; h.size } }
  8.times { Ractor.receive }
  puts "8 Ractors that hold the table: #{pss - before} KB more"
  holders.each { |r| r << 1 }.each(&:value)
  puts "300000 look-ups in the main Ractor: #{(look.call(t) * 1000).round} ms, in a Hash: #{(look.call(plain) * 1000).round} ms"
  [1, 3].each do |k|
    times = (1..k).map do
      Ractor.new(t) do |h|
        n = 0
        i = 0
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        while i < 300_000
          n += h["item#{i % 20_000}"]["id"]
          i += 1
        end
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      end
    end.map(&:value)
    puts "the same in #{k} Ractors at once: #{(times.max * 1000).round} ms"
  end
  start = now
  n = 0
  plain.each { |_, row| n += row["id"] }
  hash_ms = (now - start) * 1000
  start = now
  t.each { |_, row| n += row["id"] }
  puts "each over 20000 rows: #{((now - start) * 1000).round(1)} ms, in a Hash: #{hash_ms.round(1)} ms"
  start = now
  t.to_h
  puts "to_h: #{((now - start) * 1000).round(1)} ms"
end
