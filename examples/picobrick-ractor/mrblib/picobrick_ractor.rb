# PicobrickRactor::Server is a Picobrick::Server that gives each connection a Ractor instead of a Task. Reading a request,
# writing a response and keeping a connection alive are picobrick's own code. Picobrick::Server itself stays as it is.
#
# Why a Ractor accepts: whenever the main one starts a Ractor, it reads all the code that this one reaches anew, for it may
# have changed. Another Ractor can not change classes, and does it once.
module PicobrickRactor
  class Server < ::Picobrick::Server
    # With PicoRuby's own number, 5, the kernel turns away most of those who come at the same time, and they try again
    # after a second.
    BACKLOG = 1024

    def start
      begin
        app = PicobrickRactor.app_for_ractors(@app)
      rescue StandardError => e
        $stderr.puts "picobrick: a Task for each connection, not a Ractor: #{e.message}"
        return super
      end
      PicobrickRactor.share_constants
      listener = TCPServer.new(@host, @port, BACKLOG)
      server = dup # a server goes to a Ractor as a copy
      server.instance_variable_set(:@app, app)
      @status = server.instance_variable_set(:@status, :running)
      acceptor = Ractor.new(server) { |copy| copy.accept_with_ractors(Ractor.receive) }
      acceptor.send(listener, move: true)
      sleep_ms ACCEPT_POLL_MS while running? && acceptor.alive?
      acceptor << :stop if acceptor.alive?
      acceptor.join
      @status = :stopped
    rescue Ractor::RemoteError => e
      @status = :stopped
      $stderr.puts "picobrick: stopped: #{e.cause.class}: #{e.cause.message}"
    end

    # In the Ractor that accepts, until something is sent to it. The connections that are there go on.
    def accept_with_ractors(listener)
      until Ractor.receive(timeout: 0)
        begin
          client = listener.accept_nonblock(exception: false)
          if client.nil? || client == :wait_readable
            listener.wait_readable(0.1)
          else
            Ractor.new(self) { |server| server.serve(Ractor.receive) }.send(client, move: true)
          end
        rescue StandardError => e
          $stderr.puts "picobrick: accept failed: #{e.class}: #{e.message}"
          sleep 0.1
        end
      end
      listener.close
    end
  end

  # The same for a Rack app. Rackup::Handler.get("picobrick-ractor") finds it.
  class Handler < ::Rackup::Handler::Picobrick
    def self.run(app, **options)
      port = (options[:Port] || 8080).to_i
      server = Server.new(app: new(app, port), host: (options[:Host] || "127.0.0.1").to_s, port: port)
      RUNNING[:server] = server
      yield server if block_given?
      server.start
    end
  end

  # picobrick leaves these open to changes, and then only the main Ractor may read them
  def self.share_constants
    Ractor.make_shareable(::Picobrick::REASONS)
    Ractor.make_shareable(::Picobrick::VERSION)
    Ractor.make_shareable(::Picobrick::Response::OWN_HEADERS)
  end

  # The app as the Ractors get it. Each has a copy, so what the program may still change must not go: that raises,
  # and the server stays with Tasks, where all see the same objects.
  def self.app_for_ractors(app)
    return app if Ractor.shareable?(app)

    if app.is_a?(Proc)
      receiver = app_for_ractors(app.binding.receiver) # the program's main object, mostly
      return app.lambda? ? Ractor.shareable_lambda(self: receiver, &app) : Ractor.shareable_proc(self: receiver, &app)
    end
    copy = app.dup
    if app.is_a?(Handler) # nothing changes its variables
      copy.instance_variable_set(:@app, app_for_ractors(app.instance_variable_get(:@app)))
    elsif !app.instance_variables.empty?
      raise Ractor::IsolationError, "#{app} has #{app.instance_variables.join(", ")}, which may change"
    end
    copy.freeze
    raise Ractor::IsolationError, "#{app} can not go to a Ractor" unless Ractor.shareable?(copy)

    copy
  end
end

Rackup::Handler.register("picobrick-ractor", PicobrickRactor::Handler)
