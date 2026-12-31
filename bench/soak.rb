# soak.rb [SECONDS]: Ractors made, used and ended without a pause, to see whether the memory grows or anything stops.
# The same on CRuby. 200 Ractors wait all the time and answer now and then; meanwhile each round makes others that
# compute, raise, get objects by copy and by move, use select, monitor, timeouts and a Ractor inside a Ractor. Every
# answer is checked. One line for each 30 s: the time, the rounds, the Ractors so far, and the memory (PSS, KB).
begin
  require 'ractor'
rescue LoadError
end

LIMIT = (ARGV[0] || 60).to_i
WORDS = { 'one' => 1, 'two' => [2, 'zwei'.freeze].freeze }.freeze
class Point
  attr_reader :x
  def initialize(x) = @x = x
  def grow(n) = Point.new(@x + n)
end
class Trouble < StandardError; end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def pss
  File.open('/proc/self/smaps_rollup') do |f|
    while (line = f.gets)
      return line.split[1].to_i if line.start_with?('Pss:')
    end
  end
end
def check(what, want, got) = want == got || raise("#{what}: #{want.inspect} was to come, #{got.inspect} came")

waiting = 200.times.map { Ractor.new { while (port, n = Ractor.receive); port << n + 1; end } }
answer = Ractor::Port.new
made = 200
rounds = 0
began = now
line = 0
until (at = now - began) > LIMIT
  if at >= line
    puts "#{at.round} s, #{rounds} rounds, #{made} Ractors, #{pss} KB"
    $stdout.flush
    line += 30
  end
  rounds += 1
  n = rounds

  check('value', n * 2, Ractor.new(n) { |x| x * 2 }.value)
  check('class', n + 5, Ractor.new(Point.new(n)) { |point| point.grow(5) }.value.x)
  check('constant', 'zwei', Ractor.new { WORDS['two'][1] }.value)
  check('strings', 2000, Ractor.new(n) { |x| Array.new(200) { |i| "#{x} and #{i}".dup }.join('-').then { |s| s.size > 0 ? 2000 : 0 } }.value)

  text = 'x' * 20_000
  reader = Ractor.new { Ractor.receive.size }
  reader.send(text, move: true)
  check('move', 20_000, reader.value)

  begin
    failing = Ractor.new { Thread.current.report_on_exception = false if RUBY_ENGINE == 'ruby'; raise Trouble, 'on purpose' }
    failing.value
    raise 'no exception came'
  rescue Ractor::RemoteError => e
    check('exception', 'on purpose', e.cause.message)
  end

  check('nested', n + 3, Ractor.new(n) { |x| Ractor.new(x) { |y| y + 1 }.value + 2 }.value)

  a = Ractor.new { Ractor.receive }
  b = Ractor.new { :b }
  first, value = Ractor.select(a, b)
  check('select', [true, :b], [first == b, value])
  watch = Ractor::Port.new
  a.monitor(watch)
  a << :end
  check('monitor', :exited, watch.receive[1])
  check('timeout', nil, watch.receive(timeout: 0.001))
  watch.close

  10.times { |i| waiting[(n * 7 + i) % 200] << [answer, i] }
  check('answers', (1..10).to_a, 10.times.map { answer.receive }.sort)
  made += 11
end
waiting.each { |r| r << nil }
waiting.each(&:join)
puts "#{LIMIT} s, #{rounds} rounds, #{made} Ractors, #{pss} KB, all answers right"
