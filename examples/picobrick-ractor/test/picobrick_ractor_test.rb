class PicobrickRactorTest < Picotest::Test
  TEXT = Ractor.make_shareable({ "content-type" => "text/plain" })

  # The server runs in a task; its clients are Ractors, and the test itself.
  def serving(server, port)
    task = Task.new { server.start }
    tries = 0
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

  def with_server(app, &block)
    port = free_port
    serving(PicobrickRactor::Server.new(app: app, port: port), port, &block)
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

  def ask(port, path = "/")
    s = TCPSocket.new("127.0.0.1", port)
    get(s, path)[1]
  ensure
    s.close
  end

  # What the server says meanwhile
  def told
    said = []
    out = Object.new
    out.define_singleton_method(:puts) { |line| said << line }
    old, $stderr = $stderr, out
    yield
    said
  ensure
    $stderr = old
  end

  # At the top of a program self has no variables; in a test it has
  def self.main = Object.new
  def program(&block) = self.class.main.instance_exec(&block)

  def test_serves_and_keeps_alive
    app = program { lambda { |request| [200, { "content-type" => "text/plain" }, "hello #{request.path}"] } }
    said = told do
      with_server(app) do |port|
        s = TCPSocket.new("127.0.0.1", port)
        assert_equal [200, "hello /a"], get(s, "/a")
        assert_equal [200, "hello /b"], get(s, "/b")
        assert_equal [200, "hello /c"], get(s, "/c", "connection: close\r\n")
        assert_nil s.gets
        s.close
      end
    end
    assert_equal [], said
  end

  def test_a_silent_connection_holds_nobody
    with_server(program { ->(_) { [200, {}, "ok"] } }) do |port|
      # picobrick listens with a backlog of 5, and connect(2) in this VM would hold the task that accepts; so
      # would a sleep in the block of Array.new, which C calls
      silent = 10.times.map { sleep 0.01; TCPSocket.new("127.0.0.1", port) }
      silent.each { |s| s.write("GET / HT") }
      assert_equal "ok", ask(port)
      silent.each(&:close)
    end
  end

  def test_each_connection_is_a_ractor
    app = program { ->(_) { Ractor[:n] = (Ractor[:n] || 0) + 1; [200, {}, "#{Ractor.main?} #{Ractor[:n]}"] } }
    with_server(app) do |port|
      a = TCPSocket.new("127.0.0.1", port)
      b = TCPSocket.new("127.0.0.1", port)
      assert_equal ["false 1", "false 2", "false 1"], [get(a, "/")[1], get(a, "/")[1], get(b, "/")[1]]
      a.close
      b.close
    end
  end

  def test_the_server_of_picobrick_stays_as_it_is
    port = free_port
    server = Picobrick::Server.new(app: program { ->(_) { [200, {}, Ractor.main?.to_s] } }, port: port)
    serving(server, port) { assert_equal "true", ask(port) }
    assert_equal PicobrickRactor::Handler, Rackup::Handler.get("picobrick-ractor")
    assert_equal Rackup::Handler::Picobrick, Rackup::Handler.get("picobrick")
  end

  def test_an_error_in_the_app_is_a_500
    with_server(program { ->(r) { raise "no" if r.path == "/x"; [200, {}, "ok"] } }) do |port|
      s = TCPSocket.new("127.0.0.1", port)
      assert_equal 500, get(s, "/x")[0]
      assert_equal [200, "ok"], get(s, "/")
      s.close
    end
  end

  def test_starts_again_on_the_port
    port = free_port
    server = PicobrickRactor::Server.new(app: program { ->(_) { [200, {}, "ok"] } }, port: port)
    2.times { serving(server, port) { assert_equal "ok", ask(port) } }
    assert_equal :stopped, server.status
  end

  def test_an_outer_variable_that_may_change_keeps_the_tasks
    state = { n: 1 }
    app = program { ->(_) { [200, {}, "#{Ractor.main?} #{state[:n]}"] } }
    said = told do
      with_server(app) do |port|
        assert_equal "true 1", ask(port)
        state[:n] = 2
        assert_equal "true 2", ask(port)
      end
    end
    assert_equal 1, said.size
    assert_true said[0].include?("state")
  end

  def test_a_self_with_variables_keeps_the_tasks
    @greeting = "hi"
    said = told { with_server(->(_) { [200, {}, "#{Ractor.main?} #{@greeting}"] }) { |port| assert_equal "true hi", ask(port) } }
    assert_equal 1, said.size
    assert_true said[0].include?("@greeting")
  end

  class Plain
    def call(_request) = [200, {}, "#{Ractor.main?} #{frozen?}"]
  end

  class Greeter
    def initialize(name) = @name = name
    def call(_request) = [200, {}, "#{Ractor.main?} #{@name}"]
  end

  def test_an_object_as_the_app
    plain = Plain.new
    with_server(plain) { |port| assert_equal "false true", ask(port) }
    assert_false plain.frozen?
    said = told { with_server(Greeter.new("bob")) { |port| assert_equal "true bob", ask(port) } }
    assert_true said[0].include?("@name")
    with_server(Ractor.make_shareable(Greeter.new("bob"))) { |port| assert_equal "false bob", ask(port) }
  end

  def rack(app)
    port = free_port
    server = nil
    Task.new { PicobrickRactor::Handler.run(app, Port: port) { |s| server = s } }
    sleep 0.01 until server
    sleep 0.01 until server.running?
    yield port
  ensure
    PicobrickRactor::Handler.shutdown
    sleep 0.01 until server.status == :stopped
  end

  def test_the_rack_handler
    rack(program { ->(env) { [200, {}, ["#{Ractor.main?} ", "#{env["PATH_INFO"]} #{env["SERVER_SOFTWARE"]}"]] } }) do |port|
      assert_equal "false /a picobrick/0.2.0", ask(port, "/a")
    end
    names = ["bob"]
    said = told { rack(program { ->(_) { [200, {}, ["#{Ractor.main?} #{names[0]}"]] } }) { |port| assert_equal "true bob", ask(port) } }
    assert_true said[0].include?("names")
  end
end
