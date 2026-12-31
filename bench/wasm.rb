# On wasm: a page has one thread and no /proc.  wait N | four FIB | trip N | stay FIB
require 'ractor'
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
def ms(t) = (t * 10_000).round / 10.0
what, n = ARGV[0], ARGV[1].to_i
port = Ractor::Port.new
case what
when 'wait' # so many that wait
  t = now
  rs = []
  begin
    n.times { rs << Ractor.new { while (p = Ractor.receive); p.send(1); end } }
  rescue Exception => e
    puts "#{e.class}: #{e.message}"
  end
  rs.each { |r| r.send(port); port.receive }
  puts "#{rs.size} waiting, #{ms(now - t)} ms to make them all"
when 'four' # the same work in turn, and by four Ractors
  t = now; 4.times { fib(n) }; one = now - t
  t = now; 4.times.map { Ractor.new(n) { |x| fib(x) } }.each(&:value)
  puts "in turn #{ms(one)} ms, four Ractors #{ms(now - t)} ms"
when 'trip'
  r = Ractor.new { while (p = Ractor.receive); p.send(1); end }
  t = now
  n.times { r.send(port); port.receive }
  puts "trip #{ms((now - t) * 1000 / n)} us"
  t = now
  100.times { Ractor.new { 1 }.value }
  puts "new + value #{ms((now - t) * 10)} us"
when 'stay' # does the page go on while a Ractor computes and the main one waits?
  puts Ractor.new(n) { |x| fib(x) }.value
end
