# What many small things cost, one case a process; bench/beside.rb runs it on several builds in turn.
#   trip    one Integer from the main Ractor to another and back (us)
#   pair    the same between two Ractors (us)
#   spawn   new + value from the main Ractor (us)
#   inner   the same from inside a Ractor (us)
#   memory  four Ractors that each make 50,000 Arrays with a String and a Hash (ms, for all)
require "ractor"
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def rounds(to, n)
  back = Ractor::Port.new
  500.times { to.send(back); back.receive }
  start = now
  n.times { to.send(back); back.receive }
  (now - start) / n * 1_000_000
end

def made(n)
  Ractor.new { 1 }.value
  start = now
  n.times { Ractor.new { 1 }.value }
  (now - start) / n * 1_000_000
end

def fill(n)
  last = nil
  n.times { |i| last = ["garbage #{i} that is soon forgotten", { "a" => i }] }
  last.size
end

def echo = Ractor.new { while (port = Ractor.receive); port.send(1); end }

took = case ARGV[0]
when "trip" then rounds(echo, 20_000)
when "pair" then Ractor.new(echo) { |other| rounds(other, 20_000) }.value
when "spawn" then made(2000)
when "inner" then Ractor.new { made(5000) }.value
when "memory"
  Ractor.new { fill(1) }.value
  start = now
  (1..4).map { Ractor.new { fill(50_000) } }.each(&:value)
  (now - start) * 1000
end
puts took.round(1)
$stdout.flush
exit! 0
