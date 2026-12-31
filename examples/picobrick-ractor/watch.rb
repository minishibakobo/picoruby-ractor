# How long one visitor of app.rb waits for "/" while others keep asking for "/primes".
#   picoruby app.rb 8080 &
#   picoruby watch.rb [PORT [OTHERS]]
require "ractor"
require "ractor-socket"

PORT = (ARGV[0] || 8080).to_i
OTHERS = (ARGV[1] || 2).to_i
SECONDS = 5

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

# One request on a connection that stays; picobrick closes it after 100
def get(socket, path)
  socket.write("GET #{path} HTTP/1.1\r\nhost: localhost\r\n\r\n")
  length = 0
  while (line = socket.gets) && line != "\r\n"
    length = line.split(":")[1].to_i if line.start_with?("content-length")
  end
  socket.read(length)
end

others = OTHERS.times.map do
  Ractor.new do
    socket = TCPSocket.new("127.0.0.1", PORT)
    count = 0
    until Ractor.receive(timeout: 0)
      get(socket, "/primes")
      count += 1
    end
    count
  end
end

waits = Ractor.new do
  socket = TCPSocket.new("127.0.0.1", PORT)
  found = []
  start = now
  while now < start + SECONDS && found.size < 100
    sleep 0.05
    from = now
    get(socket, "/")
    found << (now - from) * 1000
  end
  found.sort
end.value
others.each { |other| other << :stop }

puts "/        half of the answers within #{waits[waits.size / 2].round(1)} ms, the slowest after #{waits[-1].round(1)} ms"
puts "         #{waits.size} answers in #{SECONDS} s; /primes: #{others.sum(&:value)} for #{OTHERS} others"
