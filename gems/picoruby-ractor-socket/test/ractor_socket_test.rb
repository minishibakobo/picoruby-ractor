class RactorSocketTest < Picotest::Test
  def with_server
    port = free_port
    server = begin
      TCPServer.new("127.0.0.1", port, 64)
    rescue StandardError
      TCPServer.new("127.0.0.1", port += 1, 64)
    end
    yield server, port
    server.close unless Ractor::MovedObject === server
  end

  def test_connects_inside_a_ractor
    with_server do |server, port|
      r = Ractor.new(port) do |to|
        s = TCPSocket.new("127.0.0.1", to)
        s.write("one\ntwo")
        [s.gets, s.remote_port == to, s.close]
      end
      c = server.accept
      assert_equal "one\n", c.gets
      c.write("back\n")
      assert_equal ["back\n", true, nil], r.value
      assert_equal "two", c.read
      c.close
    end
  end

  def test_moves_a_connection_with_what_was_read_ahead
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      s.write("first\nsecond\n")
      c = server.accept
      assert_equal "first\n", c.gets
      r = Ractor.new { x = Ractor.receive; line = x.gets; x.write("got #{line}"); x.close; [x.class, x.remote_host, line] }
      r.send(c, move: true)
      assert_equal "got second\n", s.gets
      assert_equal [TCPSocket, "127.0.0.1", "second\n"], r.value
      assert_raise(Ractor::MovedError) { c.gets }
      s.close
    end
  end

  # Also where an Array or an object holds it, and where C code gets it.
  def test_a_reference_that_is_left_to_a_moved_socket_raises
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      kept = [server.accept]
      held = { "io" => kept[0] }
      r = Ractor.new { c = Ractor.receive; c.write("from there\n"); c.close }
      r.send(kept[0], move: true)
      assert_equal "from there\n", s.gets
      assert_raise(Ractor::MovedError) { kept[0].gets }
      assert_raise(Ractor::MovedError) { held["io"].write("x") }
      told = begin
        IO.select(kept, nil, nil, 0)
        nil
      rescue => e
        e.class
      end
      assert_not_nil told
      r.join
      s.close
    end
  end

  # A String in a variable of the socket, as the address of the other end, goes along as a copy. What else is there moves.
  def test_what_a_moved_socket_carries
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      c = server.accept
      host = c.remote_host
      long = "x" * 5000
      list = ["in a list"]
      c.instance_variable_set(:@long, long)
      c.instance_variable_set(:@list, list)
      r = Ractor.new do
        io = Ractor.receive
        io.remote_host << "!"
        io.instance_variable_get(:@long) << "y"
        [io.remote_host, io.instance_variable_get(:@long).size, io.instance_variable_get(:@list)]
      end
      r.send(c, move: true)
      assert_equal ["127.0.0.1!", 5001, ["in a list"]], r.value
      assert_equal ["127.0.0.1", 5000], [host, long.size]
      assert_raise(Ractor::MovedError) { list.size }
      assert_raise(Ractor::MovedError) { c.remote_host }
      s.close
    end
  end

  def test_a_copy_is_refused_and_leaves_the_socket
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      c = server.accept
      r = Ractor.new { Ractor.receive }
      assert_raise(Ractor::Error) { r.send(c) }
      assert_raise(Ractor::Error) { r.send([c, proc { 1 }], move: true) }
      c.write("still\n")
      assert_equal "still\n", s.gets
      r.send(1)
      r.value
      c.close
      s.close
    end
  end

  def test_a_socket_nobody_received_is_closed
    with_server do |server, port|
      r = Ractor.new { sleep 0.05 }
      s = TCPSocket.new("127.0.0.1", port)
      r.send(server.accept, move: true)
      r.join
      assert_nil s.gets
      s.close
    end
  end

  # More of them than there are VMs: those that wait must not keep the others from running.
  def test_a_wait_stops_only_the_ractor_that_waits
    with_server do |server, port|
      clients = Array.new(12) { TCPSocket.new("127.0.0.1", port) }
      readers = clients.map do
        r = Ractor.new { c = Ractor.receive; line = c.gets; c.write(line.upcase); c.close; line }
        r.send(server.accept, move: true)
        r
      end
      assert_equal [55] * 12, Array.new(12) { Ractor.new { (1..10).sum } }.map(&:value)
      clients.reverse.each_with_index { |s, i| s.write("line #{i}\n") }
      assert_equal (0..11).map { |i| "LINE #{i}\n" }, clients.reverse.map(&:gets)
      readers.each(&:join)
      clients.each(&:close)
    end
  end

  def test_a_line_that_came_halfway_does_not_spin
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      # Its start takes CPU time too, seconds of it under RACTOR_GC_STRESS: only the wait is measured
      up = Ractor::Port.new
      r = Ractor.new(up) { |to| to << :up; Ractor.receive.gets }
      up.receive
      r.send(server.accept, move: true)
      s.write("half")
      sleep 0.05
      before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      sleep 0.3
      assert_equal true, Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - before < 0.1
      s.write(" and half\n")
      assert_equal "half and half\n", r.value
      s.close
    end
  end

  def test_accepts_inside_a_ractor
    with_server do |server, port|
      r = Ractor.new { l = Ractor.receive; Array.new(3) { c = l.accept; line = c.gets; c.close; line } }
      r.send(server, move: true)
      3.times { |i| s = TCPSocket.new("127.0.0.1", port); s.puts(i.to_s); s.close }
      assert_equal %W[0\n 1\n 2\n], r.value
    end
  end

  def test_waits_with_a_limit
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      r = Ractor.new do
        x = Ractor.receive
        early = [x.wait_readable(0.02), IO.select([x], nil, nil, 0.02)]
        Ractor.main.send(:early)
        late = [x.wait_readable(5).equal?(x), IO.select([x], nil, nil, 5)[0].size, x.gets]
        early + late
      end
      r.send(server.accept, move: true)
      assert_equal :early, Ractor.receive
      s.write("now\n")
      assert_equal [nil, nil, true, 1, "now\n"], r.value
      s.close
    end
  end

  def test_a_long_write_waits_for_the_reader
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      r = Ractor.new { c = Ractor.receive; n = 0; 100.times { n += c.write("x" * 100_000) }; c.close; n }
      r.send(server.accept, move: true)
      assert_equal 7, Ractor.new { 7 }.value
      sleep 0.05 # what the kernel keeps is full now
      assert_equal true, r.inspect.include?("running")
      got = 0
      begin
        loop { got += s.readpartial(50_000).bytesize }
      rescue EOFError
        nil
      end
      assert_equal [10_000_000, 10_000_000], [got, r.value]
      s.close
    end
  end

  def test_says_why_it_can_not_connect
    r = Ractor.new do
      TCPSocket.new("127.0.0.1", 1)
    rescue SocketError => e
      e.message
    end
    assert_equal true, r.value.include?("refused")
  end

  def test_a_peer_that_went_away_is_an_errno
    with_server do |server, port|
      s = TCPSocket.new("127.0.0.1", port)
      r = Ractor.new do
        c = Ractor.receive
        begin
          loop { c.write("x" * 100_000) }
        rescue SystemCallError => e
          e.class.to_s
        end
      end
      r.send(server.accept, move: true)
      s.write("unread")
      s.close
      assert_equal true, %w[Errno::EPIPE Errno::ECONNRESET].include?(r.value)
    end
  end

  # The main VM's own waits go on beside those of Ractors.
  def test_the_main_vm_still_waits_by_task
    with_server do |server, port|
      Ractor.new { 1 }.value
      s = TCPSocket.new("127.0.0.1", port)
      c = server.accept
      t = Task.new { c.gets }
      sleep 0.02
      s.write("task\n")
      assert_equal "task\n", (t.join; t.value)
      c.close
      s.close
    end
  end
end
