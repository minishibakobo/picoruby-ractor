# Checks the RP2350 port by itself: what `ruby rp2350/firmware.rb PICORUBY check` puts on the board in place of the shell.
# It says on the USB serial port what it found, and says all of it again every 5 seconds: rp2350/board.rb reads it.
# The UART hears only itself, inside the chip. It says the same there, for the emulator: rp2350/emulate.rb.
require 'machine'
require 'watchdog'
Watchdog.disable
require 'uart'
require 'ractor'
require 'ractor-check'
GC.scheduler_driven = true
STDIN.echo = false

UART0 = UART.new(unit: :RP2040_UART0, txd_pin: 0, rxd_pin: 1, baudrate: 115_200)
Board.uart_loop

LINES = []
FAILED = []

def tell(line)
  puts line
  UART0.write "#{line}\n"
  UART0.flush
  UART0.read # what it heard of this
end

def say(line)
  LINES << line
  tell line
end

def check(name, ok, detail)
  FAILED << name unless ok
  say "#{ok ? 'PASS' : 'FAIL'} #{name}: #{detail}"
end

def guarded(name)
  yield
rescue Exception => e
  check name, false, "#{e.message} (#{e.class})"
end

def ms(from) = ((Board.us - from) & 0x3fffffff) / 1000

def work(n)
  x = 1
  while n > 0
    x = (x * 1103 + 12345) % 65521
    n -= 1
  end
  x
end

def make_strings(n)
  size = 0
  n.times { |i| size += "#{i}-#{i * 3}".size }
  size
end

def deep(n) = [2, 1].sort { |a, b| deep(n + 1); a <=> b }

def ram(at)
  total, used, most, largest, stack = Board.ram
  say "RAM #{at}: #{used / 1024} KB used of #{total / 1024} KB, at most #{most / 1024} KB, largest free piece #{largest / 1024} KB"
  [used, most, stack]
end

# What a main Ractor does that has the UART and the USB: every 10 ms a byte goes through the UART and a dot to the USB.
# Ends when the block does: [the times, the most that one came late in ms, the bytes that did not come back]
def every_10_ms(uart)
  running = true
  times = late = heard = 0
  task = Task.new do
    last = Board.us
    while running
      sleep_ms 10
      now = Board.us
      over = ((now - last) & 0x3fffffff) / 100 - 100
      last = now
      late = over if over > late
      uart.write "u"
      times += 1
      heard += uart.read.to_s.size
      print "." if times % 10 == 0
    end
  end
  yield
  running = false
  task.join
  sleep_ms 20
  heard += uart.read.to_s.size
  puts
  [times, late / 10.0, times - heard]
end

def run(uart)
  before, = ram('at the start')
  from = Board.us
  guarded('core 1') do
    core = Ractor.new { Board.core }.value
    check 'core 1', Board.core == 0 && core == 1, "the main Ractor is on core #{Board.core}, the other on core #{core}; the first one took #{ms(from)} ms"
  end
  first, = ram('with the VM of the Ractors')
  say "RAM of the first Ractor: #{(first - before) / 1024} KB"

  from = Board.us
  work(5000)
  n = 5000 * 1000 / [ms(from), 1].max # takes about a second

  guarded('two cores at once') do
    from = Board.us
    right = [work(n), work(n + 1)]
    one = ms(from)
    from = Board.us
    other = Ractor.new(n + 1) { |m| work(m) }
    both = [work(n), other.value]
    two = ms(from)
    check 'two cores at once', both == right && two * 15 < one * 10, "1 core #{one} ms, 2 cores #{two} ms, #{one * 100 / two / 100.0} times as fast"
  end

  guarded('two cores that make objects') do
    from = Board.us
    right = [make_strings(4000), make_strings(4000)]
    one = ms(from)
    from = Board.us
    other = Ractor.new { make_strings(4000) }
    both = [make_strings(4000), other.value]
    two = ms(from)
    check 'two cores that make objects', both == right && two < one, "1 core #{one} ms, 2 cores #{two} ms, #{one * 100 / two / 100.0} times as fast"
  end

  idle = busy = nil
  guarded('every 10 ms') do
    idle = every_10_ms(uart) { sleep 2 }
    say "every 10 ms, nothing else: #{idle[0]} times, at most #{idle[1]} ms late, #{idle[2]} UART bytes lost"
    busy = every_10_ms(uart) { Task.new { work(n * 2) }.join }
    say "every 10 ms, heavy work on the same core: #{busy[0]} times, at most #{busy[1]} ms late, #{busy[2]} UART bytes lost"
    free = every_10_ms(uart) { Ractor.new(n * 2) { |m| work(m) }.value }
    check 'every 10 ms', free[2] == 0 && free[0] > 100 && free[1] <= idle[1] + 3 && free[1] < busy[1],
          "heavy work on the other core: #{free[0]} times, at most #{free[1]} ms late, #{free[2]} UART bytes lost"
  end

  guarded('writing to the flash') do
    right = work(n)
    other = Ractor.new(n) { |m| work(m) }
    wrote = 0
    10.times do
      wrote += 1 if Board.flash
      sleep_ms 20
    end
    still = other.value
    check 'writing to the flash', wrote == 10 && still == right, "#{wrote} of 10 writes are right, and the Ractor's result is #{still == right ? 'right' : 'wrong'}"
  end

  guarded('messages') do
    doubler = Ractor.new do
      while (m = Ractor.receive)
        m[0] << m[1] * 2
      end
      :ended
    end
    answer = Ractor::Port.new
    from = Board.us
    sum = 0
    500.times do |i|
      doubler << [answer, i]
      sum += answer.receive
    end
    took = (Board.us - from) & 0x3fffffff
    doubler << nil
    check 'messages', sum == 249_500 && doubler.value == :ended, "500 there and back, #{took / 500} us each"
  end

  guarded('an exception') do
    seen = begin
      Ractor.new { raise ArgumentError, 'on purpose' }.value
    rescue Ractor::RemoteError => e
      e.cause
    end
    check 'an exception', seen.is_a?(ArgumentError) && seen.message == 'on purpose', seen.inspect
  end

  guarded('a stack that is full') do
    seen = Ractor.new { begin; deep(0); rescue Exception => e; e.class.to_s; end }.value
    check 'a stack that is full', seen == 'SystemStackError' && Ractor.new { 1 + 1 }.value == 2, "#{seen}, and the next Ractor runs"
  end

  guarded('what a Ractor prints') do
    Ractor.new { 20.times { |i| puts "line #{i} from core #{Board.core} #{'=' * 40}" } }.value
    check 'what a Ractor prints', true, 'puts does not raise'
  end

  guarded('many at once') do
    from = Board.us
    values = Array.new(20) { |i| Ractor.new(i) { |k| sleep 0.05; k * k } }.map { |r| r.value }
    check 'many at once', values == Array.new(20) { |i| i * i }, "20 Ractors that wait 50 ms: #{ms(from)} ms"
  end

  guarded('one after another') do
    GC.start
    Ractor.new { GC.start }.value
    settled = Board.ram[1]
    from = Board.us
    200.times { |i| Ractor.new(i) { |k| k + 1 }.value == i + 1 or raise 'wrong value' }
    took = ms(from)
    GC.start
    Ractor.new { GC.start }.value
    grown = Board.ram[1] - settled
    check 'one after another', grown < 8192, "200 Ractors, #{took / 200.0} ms each, #{grown} bytes more in use"
  end

  used = Board.ram[1]
  ract = begin
    require 'ract'
  rescue LoadError
    nil # the firmware was built without it
  end
  unless ract.nil?
    guarded('go') do
      taken = nil
      every = every_10_ms(uart) { taken = Ract.go { [work(n * 2), Board.core] }.value }
      check 'go', taken == [work(n * 2), 1] && every[2] == 0 && every[1] <= idle[1] + 15,
            "go { } ran on core #{taken[1]}; every 10 ms meanwhile: at most #{every[1]} ms late, #{every[2]} UART bytes lost; Ract takes #{(Board.ram[1] - used) / 1024} KB"
      many = Ract.all([1, 2, 3].map { |i| Ract.go { i * n } })
      check 'Ract.all', many == [n, 2 * n, 3 * n], many.inspect
    end
  end

  GC.start
  _, _, stack = ram('at the end')
  check 'the stack of core 1', stack > 0 && stack <= 16 * 1024 - 512, "at most #{stack} of 16384 bytes"
end

begin
  sleep 3 # for the USB
  say 'START'
  run(UART0)
rescue Exception => e
  check 'the check itself', false, "#{e.message} (#{e.class})"
end
RESULT = FAILED.empty? ? 'RESULT PASS' : "RESULT FAIL: #{FAILED.join(', ')}"
loop do
  tell ''
  tell '== report'
  LINES.each { |line| tell line }
  tell RESULT
  tell '== end'
  sleep 5
end
