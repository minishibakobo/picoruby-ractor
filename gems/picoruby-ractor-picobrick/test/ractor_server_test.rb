class RactorServerTest < Picotest::Test
  # The server runs in a task; its clients are Ractors, and the test itself.
  def with_server(app, **options)
    port = free_port
    tries = 0
    server = Picobrick::RactorServer.new(app: app, port: port, **options)
    task = Task.new { server.start }
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue SocketError
      raise "the server did not start" if (tries += 1) > 250

      sleep 0.02
      retry
    end
    yield port
  ensure
    server.shutdown
    task.join
  end

  def get(socket, path, headers = "")
    socket.write("GET #{path} HTTP/1.1\r\nhost: x\r\n#{headers}\r\n")
    status = socket.gets.to_s.split(" ")[1].to_i
    length = 0
    while (line = socket.gets) && line != "\r\n"
      length = line.split(":")[1].to_i if line.start_with?("content-length")
    end
    [status, socket.read(length)]
  end

  def app = Ractor.shareable_lambda { |request| [200, { "content-type" => "text/plain" }, "hello #{request.path}"] }

  def test_serves_and_keeps_alive
    with_server(app) do |port|
      s = TCPSocket.new("127.0.0.1", port)
      assert_equal [200, "hello /a"], get(s, "/a")
      assert_equal [200, "hello /b"], get(s, "/b")
      assert_equal [200, "hello /c"], get(s, "/c", "connection: close\r\n")
      assert_nil s.gets
      s.close
    end
  end

  def test_a_silent_connection_holds_nobody
    with_server(app) do |port|
      # picobrick listens with a backlog of 5, and connect(2) in this VM would hold the task that accepts; so
      # would a sleep in the block of Array.new, which C calls
      silent = 10.times.map { sleep 0.01; TCPSocket.new("127.0.0.1", port) }
      silent.each { |s| s.write("GET / HT") }
      s = TCPSocket.new("127.0.0.1", port)
      assert_equal [200, "hello /"], get(s, "/")
      s.close
      silent.each(&:close)
    end
  end

  def test_each_connection_is_a_ractor
    app = Ractor.shareable_lambda { |_| Ractor[:n] = (Ractor[:n] || 0) + 1; [200, {}, "#{Ractor.main?} #{Ractor[:n]}"] }
    with_server(app) do |port|
      a = TCPSocket.new("127.0.0.1", port)
      b = TCPSocket.new("127.0.0.1", port)
      assert_equal ["false 1", "false 2", "false 1"], [get(a, "/")[1], get(a, "/")[1], get(b, "/")[1]]
      a.close
      b.close
    end
  end

  def test_an_error_in_the_app_is_a_500
    with_server(Ractor.shareable_lambda { |r| raise "no" if r.path == "/x"; [200, {}, "ok"] }) do |port|
      s = TCPSocket.new("127.0.0.1", port)
      assert_equal 500, get(s, "/x")[0]
      assert_equal [200, "ok"], get(s, "/")
      s.close
    end
  end

  def test_refuses_an_app_that_can_not_be_shared
    list = []
    assert_raise(ArgumentError) { Picobrick::RactorServer.new(app: ->(_) { list << 1 }) }
  end
end
