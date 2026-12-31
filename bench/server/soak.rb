# ruby soak.rb SECONDS COMMAND...: one server, http.rb with a Ractor for each connection, under a load that does
# not stop: half of wrk's connections close after each request, half stay. Every 30 s: requests a second and the memory.
require 'socket'

seconds = ARGV.shift.to_i
port = 20_000 + rand(4000)
server = spawn(*ARGV, "#{__dir__}/http.rb", 'accept', 'ok', port.to_s, out: File::NULL, err: '/tmp/web-soak.log')
at_exit { Process.kill(:KILL, server) rescue nil }
began = Time.now
begin
  TCPSocket.new('127.0.0.1', port).close
rescue SystemCallError
  abort "did not start: #{File.read('/tmp/web-soak.log')[0, 300]}" if Time.now - began > 15
  sleep 0.05
  retry
end
total = bad = 0
began = Time.now
while (at = (Time.now - began).round) < seconds
  loads = [%w[-c16 -H connection:\ close], %w[-c16]].map do |options|
    IO.popen(['wrk', '-t1', '-d30', '--timeout', '10', *options, "http://127.0.0.1:#{port}/x"])
  end
  texts = loads.map { |io| io.read.tap { io.close } }
  counts = texts.map { |t| t[/(\d+) requests in/, 1].to_i }
  total += counts.sum
  bad += texts.sum { |t| t[/Non-2xx.*: (\d+)/, 1].to_i + t[/Socket errors: (.*)/, 1].to_s.scan(/\d+/).sum(&:to_i) }
  abort "the server ended: #{File.read('/tmp/web-soak.log')[-500..]}" if Process.wait(server, Process::WNOHANG)
  puts "#{at + 30} s, #{counts.map { |c| c / 30 }.join(' + ')} requests/s, #{total} so far, #{bad} failed, #{File.read("/proc/#{server}/smaps_rollup")[/^Pss:\s+(\d+)/, 1]} KB"
  $stdout.flush
end
