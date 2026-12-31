# WebSockets, with their handshake and frames: ws.rb KIND WAY MICROSECONDS PORT [MEMBERS]   (PicoRuby with RACTOR_WEB=1, or CRuby)
#   KIND  line   a line there and back, no WebSocket: what the frames cost shows against it
#         ws     a message there and back
#         room   what one says goes to all MEMBERS of its room, itself too; the first MEMBERS that connect are a room
#   WAY   task   one for each connection (a Thread on CRuby)
#         fiber  one for each connection, and a loop that looks which can go on (IO.select) and resumes them
#         ractor one for each connection. In a room these read, and one more Ractor for each room writes to all
#         room   (KIND room) one Ractor for each room, which reads and writes for all of it (IO.select)
# Each message is computed on for so many microseconds before it is answered.
require "socket"
if RUBY_ENGINE == "ruby"
  Task = Thread
  Warning[:experimental] = false
else
  require "ractor"
  require "ractor-socket"
  class BasicSocket # a line that came halfway does not keep the caller spinning
    alias __rbuf_fill_now __rbuf_fill
    private def __rbuf_fill
      while (n = __rbuf_fill_now).nil?
        queue = Task::Queue.new
        BasicSocket.__wait_add(fileno, false, queue)
        queue.pop
      end
      n
    end
  end
end
KIND = ARGV[0].dup.freeze
WAY, US, PORT, MEMBERS = ARGV[1], ARGV[2].to_i, ARGV[3].to_i, ARGV[4].to_i
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

module Work
  def self.spin(n)
    x = i = 0
    while i < n
      x += i & 7
      i += 1
    end
    x
  end
end

module WS
  GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11".freeze
  MASK = 0xffffffff
  def self.sha1(text) # there is no SHA-1 that both have in a Ractor. Only the handshake needs it
    h0, h1, h2, h3, h4 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0
    data = text.b + "\x80".b
    data << "\0".b while data.bytesize % 64 != 56
    data << [0, text.bytesize * 8].pack("NN")
    at = 0
    while at < data.bytesize
      w = data.byteslice(at, 64).unpack("N*")
      i = 16
      while i < 80
        x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
        w << (((x << 1) | (x >> 31)) & MASK)
        i += 1
      end
      a, b, c, d, e = h0, h1, h2, h3, h4
      i = 0
      while i < 80
        if i < 20 then f, k = (b & c) | ((b ^ MASK) & d), 0x5a827999
        elsif i < 40 then f, k = b ^ c ^ d, 0x6ed9eba1
        elsif i < 60 then f, k = (b & c) | (b & d) | (c & d), 0x8f1bbcdc
        else f, k = b ^ c ^ d, 0xca62c1d6
        end
        t = ((((a << 5) | (a >> 27)) & MASK) + f + e + k + w[i]) & MASK
        e, d, c, b, a = d, c, ((b << 30) | (b >> 2)) & MASK, a, t
        i += 1
      end
      h0, h1, h2, h3, h4 = (h0 + a) & MASK, (h1 + b) & MASK, (h2 + c) & MASK, (h3 + d) & MASK, (h4 + e) & MASK
      at += 64
    end
    [h0, h1, h2, h3, h4].pack("NNNNN")
  end

  def self.answer(key) = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{[sha1(key + GUID)].pack("m0")}\r\n\r\n"

  def self.shake(socket)
    key = nil
    while (line = socket.gets) && line != "\r\n"
      key = line.split(":", 2)[1].strip if line.downcase.start_with?("sec-websocket-key:")
    end
    socket.write(answer(key))
  end

  def self.frame(text, op = 1)
    n = text.bytesize
    (n < 126 ? [0x80 | op, n].pack("CC") : [0x80 | op, 126, n].pack("CCn")) << text
  end

  # Takes the first frame off buffer: [op, text], or nil when it has not all come. Up to 64 KB, in one frame.
  def self.take(buffer)
    have = buffer.bytesize
    return nil if have < 6

    n = buffer.getbyte(1) & 127
    at = 2
    if n == 126
      return nil if have < 8

      n = (buffer.getbyte(2) << 8) | buffer.getbyte(3)
      at = 4
    end
    return nil if have < at + 4 + n

    op = buffer.getbyte(0) & 15
    mask = buffer.byteslice(at, 4).unpack1("N")
    text = buffer.byteslice(at + 4, n)
    text << "\0" while text.bytesize % 4 != 0
    text = text.unpack("N*").map { |x| x ^ mask }.pack("N*").byteslice(0, n)
    buffer.replace(buffer.byteslice(at + 4 + n, have))
    [op, text]
  end
end

# What has come from one connection: whole messages, whatever the kind
class Inbox
  def initialize(kind)
    @kind = kind
    @buffer = "".b
  end

  # Yields what came whole; false when the connection has ended. Does not wait.
  def pump(socket)
    piece = socket.read_nonblock(4096, exception: false)
    return true if piece == :wait_readable
    return false if piece.nil? || piece.empty?

    @buffer << piece
    if @kind == "line"
      while (at = @buffer.index("\n"))
        yield @buffer.slice!(0, at + 1)
      end
    else
      while (m = WS.take(@buffer))
        return false if m[0] == 8

        m[0] == 9 ? socket.write(WS.frame(m[1], 10)) : yield(m[1])
      end
    end
    true
  rescue SystemCallError, IOError
    false
  end

  # Every message until the end of the connection, waiting in between
  def self.each(socket, kind, &block)
    inbox = new(kind)
    WS.shake(socket) unless kind == "line"
    socket.wait_readable while inbox.pump(socket, &block)
    socket.close
  rescue SystemCallError, IOError
    nil
  end

  # The same for many, in one loop. With a Fiber for each, that keeps where its connection is
  def self.loop_over(sockets, server, kind, fibers, take_in, &block)
    all = server ? [server] + sockets : sockets.dup
    states = {}
    sockets.each { |s| states[s] = new(kind) }
    until all.empty?
      IO.select(all)[0].each do |s|
        if s.equal?(server)
          c = server.accept
          c.setsockopt(6, 1, 1)
          WS.shake(c) unless kind == "line"
          take_in.call(c)
          all << c
          states[c] = Fiber.new do |x|
            inbox = Inbox.new(kind)
            Fiber.yield true while inbox.pump(x) { |m| block.call(x, m) }
            false
          end
        elsif !(fibers ? states[s].resume(s) : states[s].pump(s) { |m| block.call(s, m) })
          all.delete(s)
          states.delete(s)
          s.close
        end
      end
    end
  end
end

def out(kind, text) = kind == "line" ? text : WS.frame(text)

t = 3.times.map { a = now; Work.spin(300_000); now - a }.min
ROUNDS = (300_000 / (t * 1_000_000) * US).to_i
if RUBY_ENGINE == "ruby"
  server = TCPServer.new("127.0.0.1", PORT)
  server.listen(1024)
else
  server = TCPServer.new("127.0.0.1", PORT, 1024)
end
room_of = [] # by the order of coming
rooms = []
join = lambda do |s|
  rooms << [] if rooms.empty? || rooms[-1].size == MEMBERS
  rooms[-1] << s
  room_of[s.fileno] = rooms[-1]
end
reply = lambda do |s, m|
  Work.spin(ROUNDS)
  text = out(KIND, m)
  KIND == "room" ? room_of[s.fileno].each { |x| x.write(text) } : s.write(text)
end

if WAY == "fiber"
  Inbox.loop_over([], server, KIND, true, KIND == "room" ? join : ->(_) {}, &reply)
elsif WAY == "task"
  while (s = server.accept)
    s.setsockopt(6, 1, 1)
    join.call(s) if KIND == "room"
    ->(x) { Task.new { Inbox.each(x, KIND) { |m| reply.call(x, m) } } }.call(s)
  end
else # a Ractor accepts, and starts the others
  acceptor = Ractor.new(KIND, WAY, ROUNDS, MEMBERS) do |kind, way, rounds, members|
    listener = Ractor.receive
    room = nil
    count = 0
    while (client = listener.accept)
      client.setsockopt(6, 1, 1)
      if kind != "room"
        Ractor.new(kind, rounds) do |k, n|
          me = Ractor.receive
          Inbox.each(me, k) { |m| Work.spin(n); me.write(out(k, m)) }
        end.send(client, move: true)
        next
      end
      if count % members == 0
        room = if way == "room"
          Ractor.new(members, rounds) do |size, n|
            sockets = Array.new(size)
            i = 0
            while i < size
              WS.shake(sockets[i] = Ractor.receive)
              i += 1
            end
            Inbox.loop_over(sockets, nil, "room", false, nil) do |_, m|
              Work.spin(n)
              text = WS.frame(m)
              sockets.each { |x| x.write(text) }
            end
          end
        else
          Ractor.new do
            sockets = []
            while (m = Ractor.receive)
              next sockets << m unless m.is_a?(String)

              text = WS.frame(m)
              sockets.each { |x| x.write(text) }
            end
          end
        end
      end
      count += 1
      if way == "room"
        room.send(client, move: true)
      else
        room.send(client.dup, move: true) # one end to write to, the other to read from
        Ractor.new(room, rounds) do |to, n|
          Inbox.each(Ractor.receive, "room") { |m| Work.spin(n); to << m }
        end.send(client, move: true)
      end
    end
  end
  acceptor.send(server, move: true)
  acceptor.join
end
