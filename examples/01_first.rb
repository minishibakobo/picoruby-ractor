require 'ractor'

# A block on its own: it runs beside this program and shares no object with it
def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
r = Ractor.new(20) { |n| fib(n) }
p r.value                                   # => 6765

# Messages: a Ractor waits for what others send it
doubler = Ractor.new do
  loop do
    port, n = Ractor.receive
    port << n * 2
  end
end
answer = Ractor::Port.new
[1, 2, 3].each { |n| doubler << [answer, n] }
p 3.times.map { answer.receive }            # => [2, 4, 6]

# What a block can not take along is refused when the Ractor is made
list = [1]
begin
  Ractor.new { list << 2 }
rescue Ractor::IsolationError => e
  puts e.message
end

# A move hands over the bytes of a long String without a copy
text = "x" * 100_000
p Ractor.new { Ractor.receive.size }.send(text, move: true).value   # => 100000
begin
  text.size
rescue Ractor::MovedError => e
  puts e.message                            # => can not send any methods to a moved object
end
