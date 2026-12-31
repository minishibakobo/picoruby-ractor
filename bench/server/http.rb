# The same HTTP server put together in several ways: http.rb SHAPE WORK PORT   (needs a build with RACTOR_WEB=1)
#   SHAPE  task     Tasks for everything, one for each connection
#          awake    as task, with one more Task that only passes on: the main VM never sleeps
#          conn     a Task accepts; one Ractor for each connection reads, works and writes
#          accept   as conn, but a Ractor accepts (Picobrick::RactorServer)
#          work     Tasks accept, read and write; 4 Ractors do the work, a message there and one back for each request
#          stages   a Ractor reads, another works, a third writes; the socket goes round with each request
#          spread   as stages, with one more idle Ractor for each connection: on 3 VMs, three for each put all the
#                   workers on the same VM, as a new Ractor goes where the fewest are
#   WORK   ok, json, or the number of microseconds to compute
# picobrick's own code reads and writes in all of them.
require "socket"
require "json"
require "ractor"
require "ractor-socket"
require "picobrick"
require "picobrick-ractor"

class << TCPServer # picobrick listens with a backlog of 5
  alias __new new
  def new(host, port, backlog = 1024) = __new(host, port, backlog)
end

class BasicSocket # a line that came halfway does not keep the caller spinning, as in picoruby-ractor-socket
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

SHAPE, WORK, PORT = ARGV
TEXT = Ractor.make_shareable({ "content-type" => "text/plain" })
OPTIONS = Ractor.make_shareable({ max_keep_alive_requests: 1_000_000 })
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

  def self.answer(work, path)
    return "ok\n" if work == 0
    return "#{spin(work)}\n" if work > 0

    rows = (1..20).map { |i| { "id" => i, "name" => "user #{i}", "email" => "user#{i}@example.com", "score" => i * 1.25, "active" => i.odd? } }
    JSON.generate({ "path" => path, "count" => rows.size, "users" => rows })
  end
end
# 0: ok, -1: json, else rounds
work = case WORK
when "ok" then 0
when "json" then -1
else
  t = 3.times.map { a = now; Work.spin(300_000); now - a }.min
  (300_000 / (t * 1_000_000) * WORK.to_i).to_i
end

module Picobrick
  # Waits for the listener instead of looking every 10 ms
  class WaitingServer < Server
    def accept_loop
      while running?
        client = @listener.accept_nonblock(exception: false)
        if client.nil? || client == :wait_readable
          @listener.wait_readable(0.1)
        else
          spawn_connection(client)
        end
      end
    end
  end

  class ConnServer < WaitingServer
    def spawn_connection(client) = RactorServer.serve(client, @app, OPTIONS)
  end

  # Each of the stages of one connection. What goes on is [socket, ..], moved.
  class Stage < Server
    def running? = true
    def read(client) = read_request(client)
  end

  class StagesServer < WaitingServer
    def spawn_connection(client)
      (@idle ||= []) << Ractor.new { Ractor.receive } if SHAPE == "spread"
      writer = Ractor.new do
        back = Ractor.receive
        while (m = Ractor.receive)
          socket, body = m
          Response.write(socket, 200, TEXT, body, keep_alive: true)
          back.send(socket, move: true)
        end
      end
      worker = Ractor.new(writer, @app) do |to, app|
        while (m = Ractor.receive)
          socket, path = m
          body = app.call(path)[2]
          to.send([socket, body], move: true)
        end
        to << nil
      end
      reader = Ractor.new(worker) do |to|
        stage = Stage.new(app: nil)
        while (socket = Ractor.receive)
          request = begin
            stage.read(socket)
          rescue StandardError
            nil
          end
          break socket.close unless request

          to.send([socket, request.path], move: true)
        end
        to << nil
      end
      writer << reader
      reader.send(client, move: true)
    end
  end
end

# picobrick leaves these open to changes, which other Ractors then may not read
Ractor.make_shareable(Picobrick::REASONS)
Ractor.make_shareable(Picobrick::Response::OWN_HEADERS)
options = { port: PORT.to_i, **OPTIONS }
case SHAPE
when "task", "awake"
  Task.new { Task.pass while true } if SHAPE == "awake"
  Picobrick::WaitingServer.new(app: ->(r) { [200, TEXT, Work.answer(work, r.path)] }, **options).start
when "conn", "accept"
  app = Ractor.shareable_lambda { |r| [200, TEXT, Work.answer(work, r.path)] }
  Picobrick.const_get(SHAPE == "conn" ? "ConnServer" : "RactorServer").new(app: app, **options).start
when "work"
  pool = (0...4).map { Ractor.new(work) { |w| while (m = Ractor.receive); port, path = m; port << Work.answer(w, path); end } }
  turn = 0
  ports = {}
  app = lambda do |r|
    port = (ports[Task.current] ||= Ractor::Port.new)
    pool[(turn += 1) & 3] << [port, r.path]
    [200, TEXT, port.receive]
  end
  Picobrick::WaitingServer.new(app: app, **options).start
when "stages", "spread"
  Picobrick::StagesServer.new(app: Ractor.shareable_lambda { |path| [200, TEXT, Work.answer(work, path)] }, **options).start
end
