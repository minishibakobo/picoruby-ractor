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
UART0.write '?'
sleep_ms 20
UART_HEARS = UART0.read.to_s.size == 1 # the emulator's UART can not hear itself

LINES = []
FAILED = []

# Ract's own code calls methods named run, say and the like. A method of such a name at the top level would go over to the
# Ractors with everything that it uses, so the names here are long.
def check_tell(line)
  puts line
  UART0.write "#{line}\n"
  UART0.flush
  UART0.read # what it heard of this
end

def check_say(line)
  LINES << line
  check_tell line
end

def check_that(name, ok, detail)
  FAILED << name unless ok
  check_say "#{ok ? 'PASS' : 'FAIL'} #{name}: #{detail}"
end

# What is in use when both VMs have collected their garbage
def ram_settled
  GC.start
  Ractor.new { GC.start }.value
  Board.ram[1]
end

def check_part(name)
  yield
  check_say "RAM after '#{name}': #{ram_settled / 1024} KB in use"
rescue Exception => e
  why = e.cause
  check_that name, false, "#{e.message} (#{e.class}#{", #{why.message}, #{why.class}" if why})"
end

def ms_since(from) = ((Board.us - from) & 0x3fffffff) / 1000

def heavy_work(n)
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

def ram_say(at)
  total, used, most, largest, stack = Board.ram
  check_say "RAM #{at}: #{used / 1024} KB used of #{total / 1024} KB, at most #{most / 1024} KB, largest free piece #{largest / 1024} KB"
  [used, most, stack]
end

# What a main Ractor does that has the UART and the USB: every 10 ms a byte goes through the UART and a dot to the USB.
# Ends when the block does: [the times, the most that one came late in ms, the bytes that did not come back, how long]
def every_10_ms(uart)
  from = Board.us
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
  took = ms_since(from)
  running = false
  task.join
  sleep_ms 20
  heard += uart.read.to_s.size
  puts
  [times, late / 10.0, UART_HEARS ? times - heard : 0, took]
end

def check_all(uart)
  check_say 'SKIP UART: it does not hear itself here, so what it loses is not known' unless UART_HEARS
  GC.start
  before, = ram_say('at the start')
  from = Board.us
  check_part('core 1') do
    core = Ractor.new { Board.core }.value
    check_that 'core 1', Board.core == 0 && core == 1, "the main Ractor is on core #{Board.core}, the other on core #{core}; the first one took #{ms_since(from)} ms"
  end
  first, = ram_say('with the VM of the Ractors')
  check_say "RAM of the first Ractor: #{(first - before) / 1024} KB"

  from = Board.us
  heavy_work(5000)
  n = 5000 * 1000 / [ms_since(from), 1].max # takes about a second

  check_part('two cores at once') do
    from = Board.us
    right = [heavy_work(n), heavy_work(n + 1)]
    one = ms_since(from)
    from = Board.us
    other = Ractor.new(n + 1) { |m| heavy_work(m) }
    both = [heavy_work(n), other.value]
    two = ms_since(from)
    check_that 'two cores at once', both == right && two * 15 < one * 10, "1 core #{one} ms, 2 cores #{two} ms, #{one * 100 / two / 100.0} times as fast"
  end

  check_part('two cores that make objects') do
    from = Board.us
    right = [make_strings(4000), make_strings(4000)]
    one = ms_since(from)
    from = Board.us
    other = Ractor.new { make_strings(4000) }
    both = [make_strings(4000), other.value]
    two = ms_since(from)
    check_that 'two cores that make objects', both == right && two < one, "1 core #{one} ms, 2 cores #{two} ms, #{one * 100 / two / 100.0} times as fast"
  end

  idle = busy = nil
  check_part('every 10 ms') do
    idle = every_10_ms(uart) { sleep 2 }
    check_say "every 10 ms, nothing else: #{idle[0]} times in #{idle[3]} ms, at most #{idle[1]} ms late, #{idle[2]} UART bytes lost"
    busy = every_10_ms(uart) { Task.new { heavy_work(n * 2) }.join }
    check_say "every 10 ms, heavy work on the same core: #{busy[0]} times in #{busy[3]} ms, at most #{busy[1]} ms late, #{busy[2]} UART bytes lost"
    free = every_10_ms(uart) { Ractor.new(n * 2) { |m| heavy_work(m) }.value }
    check_that 'every 10 ms', free[2] == 0 && free[0] > 100 && free[1] <= idle[1] + 3 && free[3] < busy[3] + 100,
          "heavy work on the other core: #{free[0]} times in #{free[3]} ms, at most #{free[1]} ms late, #{free[2]} UART bytes lost"
  end

  check_part('writing to the flash') do
    right = heavy_work(n)
    other = Ractor.new(n) { |m| heavy_work(m) }
    wrote = 0
    10.times do
      wrote += 1 if Ractor.with_flash { Board.flash }
      sleep_ms 20
    end
    still = other.value
    check_that 'writing to the flash', wrote == 10 && still == right, "#{wrote} of 10 writes are right, and the Ractor's result is #{still == right ? 'right' : 'wrong'}"
  end

  check_part('messages') do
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
      sum += answer.receive(timeout: 5) || raise("no answer to message #{i}")
    end
    took = (Board.us - from) & 0x3fffffff
    doubler << nil
    check_that 'messages', sum == 249_500 && doubler.value == :ended, "500 there and back, #{took / 500} us each"
  end

  check_part('an exception') do
    seen = begin
      Ractor.new { raise ArgumentError, 'on purpose' }.value
    rescue Ractor::RemoteError => e
      e.cause
    end
    check_that 'an exception', seen.is_a?(ArgumentError) && seen.message == 'on purpose', seen.inspect
  end

  check_part('a stack that is full') do
    seen = Ractor.new { begin; deep(0); rescue Exception => e; e.class.to_s; end }.value
    check_that 'a stack that is full', seen == 'SystemStackError' && Ractor.new { 1 + 1 }.value == 2, "#{seen}, and the next Ractor runs"
  end

  check_part('what a Ractor prints') do
    Ractor.new { 20.times { |i| puts "line #{i} from core #{Board.core} #{'=' * 40}" } }.value
    check_that 'what a Ractor prints', Ractor.new { $stdout.write('ab', 1) }.value == 3, 'puts and write do not raise'
  end

  check_part('pausing the Ractors') do
    counter = Ractor.new { count = 0; count += 1 until Ractor.receive(timeout: 0); count }
    seen = begin
      Ractor.with_flash { Ractor.receive(timeout: 5) }
    rescue Ractor::Error => e
      e.message
    end
    answer = Ractor::Port.new
    echo = Ractor.new(answer) { |port| 200.times { port << Ractor.receive } }
    200.times { |i| Ractor.with_flash { echo << i } } # core 1 stops anywhere, but not with a lock
    sum = 0
    200.times { sum += answer.receive(timeout: 5) || 0 }
    counter << true
    check_that 'pausing the Ractors', seen.to_s.include?('paused') && sum == 19_900 && counter.value > 0, "to wait in the block: #{seen.inspect}; 200 messages sent in it came (#{sum})"
  end

  check_part('many at once') do
    from = Board.us
    values = Array.new(20) { |i| Ractor.new(i) { |k| sleep 0.05; k * k } }.map { |r| r.value }
    check_that 'many at once', values == Array.new(20) { |i| i * i }, "20 Ractors that wait 50 ms: #{ms_since(from)} ms"
  end

  check_part('one after another') do
    before = ram_settled
    from = Board.us
    200.times { |i| Ractor.new(i) { |k| k + 1 }.value == i + 1 or raise 'wrong value' }
    took = ms_since(from)
    grown = ram_settled - before
    check_that 'one after another', grown < 8192, "200 Ractors, #{took / 200.0} ms each, #{grown} bytes more in use"
  end

  used = ram_settled
  ract = begin
    require 'ract'
  rescue LoadError
    nil # the firmware was built without it
  end
  unless ract.nil?
    check_part('go') do
      check_say "RAM of require 'ract': #{(ram_settled - used) / 1024} KB"
      from = Board.us
      first = Ract.go { Board.core }.value
      check_say "the first go { } took #{ms_since(from)} ms, with what Ract needs in both VMs"
      from = Board.us
      task = Ract.go { 1 }
      started = ms_since(from)
      task.value
      check_say "the next go { }: #{started} ms to start it, #{ms_since(from)} ms with its value"
      check_say "RAM of Ract after the first go { }: #{(ram_settled - used) / 1024} KB"
      taken = nil
      every = every_10_ms(uart) { taken = Ract.go { [heavy_work(n * 2), Board.core] }.value }
      check_that 'go', first == 1 && taken == [heavy_work(n * 2), 1] && every[2] == 0 && every[1] <= idle[1] + 15,
            "go { } ran on core #{taken[1]}; every 10 ms meanwhile: at most #{every[1]} ms late, #{every[2]} UART bytes lost"
      many = Ract.all([1, 2, 3].map { |i| Ract.go { i * n } })
      check_that 'Ract.all', many == [n, 2 * n, 3 * n], many.inspect
    end
  end

  GC.start
  _, _, stack = ram_say('at the end')
  check_that 'the stack of core 1', stack > 0 && stack <= 16 * 1024 - 512, "at most #{stack} of 16384 bytes"
end

begin
  sleep 3 # for the USB
  check_say 'START'
  check_all(UART0)
rescue Exception => e
  check_that 'the check itself', false, "#{e.message} (#{e.class})"
end
RESULT = FAILED.empty? ? 'RESULT PASS' : "RESULT FAIL: #{FAILED.join(', ')}"
loop do
  check_tell ''
  check_tell '== report'
  LINES.each { |line| check_tell line }
  check_tell RESULT
  check_tell '== end'
  sleep 5
end
