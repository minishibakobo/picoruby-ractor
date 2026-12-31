# picobrick itself stays as it is: reading a request, writing a response and keeping a connection alive are its own.
# What is new is how a connection gets to who serves it: a Ractor accepts, and starts one for each connection. The
# main Ractor could do that too, but whenever it starts one it reads all the code that this one reaches anew, for it
# may have changed; another Ractor can not change classes, and does it once.
#
# The file runs on CRuby too.

module Picobrick # :nodoc:
  # Picobrick::Server with a Ractor for each connection instead of a Task. A Ractor accepts them.
  #
  #   app = Ractor.shareable_lambda { |request| [200, { "content-type" => "text/plain" }, "hello\n"] }
  #   Picobrick::RactorServer.new(app: app, port: 8080).start
  class RactorServer < Server
    # What a Ractor needs to serve a connection: the server without its listener.
    class Connection < Server # :nodoc: all
      def running? = true
    end

    # call-seq:
    #   Picobrick::RactorServer.new(app:, **options) -> server
    #
    # The app answers <tt>call(request)</tt> with <tt>[status, headers, body]</tt>. It has to be shareable: a
    # Ractor.shareable_lambda, a frozen object, a class or a module; otherwise ArgumentError. The options are those of
    # Picobrick::Server, as +host+ and +port+.
    def initialize(app:, **options)
      super
      raise ArgumentError, "the app has to be shareable: Ractor.shareable_lambda { |request| ... }" unless Ractor.shareable?(app)

      @options = Ractor.make_shareable(options)
      # picobrick leaves these open to changes, which other Ractors then may not read
      Ractor.make_shareable(REASONS)
      Ractor.make_shareable(Response::OWN_HEADERS)
    end

    # :stopdoc:

    def accept_loop
      @acceptor = Ractor.new(@app, @options) do |app, options|
        RactorServer.accept(Ractor.receive, app, options)
      end
      listener = @listener
      @listener = nil
      @acceptor.send(listener, move: true)
      @acceptor.join
    end

    def shutdown
      super
      @acceptor&.send(:stop)
    end

    alias stop shutdown

    # In the Ractor that accepts, until something is sent to it. The connections there are go on.
    def self.accept(listener, app, options)
      until Ractor.receive(timeout: 0)
        begin
          client = listener.accept_nonblock(exception: false)
          if client.nil? || client == :wait_readable
            listener.wait_readable(0.1)
          else
            serve(client, app, options)
          end
        rescue StandardError => e
          $stderr.puts "picobrick: accept failed: #{e.class}: #{e.message}"
          sleep 0.1
        end
      end
      listener.close
    end

    def self.serve(client, app, options)
      Ractor.new(app, options) do |app, options|
        Connection.new(app: app, **options).serve(Ractor.receive)
      end.send(client, move: true)
    end
  end
end
