# The waits of the sockets in a Ractor: only the Ractor that waits stops, also where it shares its VM with others.
# picoruby-socket's own go by Task::Queue and the scheduler of the main VM, which keeps them.
#
# The classes of picoruby-socket go to a Ractor as they are (src/ractor_socket.c says which of their methods in C may),
# but for the methods in Ractor::Sockets and Ractor::Connects. The main Ractor's classes stay as picoruby-socket made them.
class Ractor
  # Whether fd is ready before `timeout` seconds have passed; nil waits as long as it takes
  def self.__ready?(fd, write, timeout)
    deadline = __deadline(timeout)
    while AGAIN.equal?(found = __wait_fd(fd, write, deadline))
      Task.pass
    end
    found
  end

  # call-seq:
  #   Ractor.select_io(readers, writers = nil, timeout: nil) -> [readers, writers, []] or nil
  #
  # Waits until one of the IOs is ready, and answers as IO.select does. IO.select waits in C, where it stops all the Ractors
  # that share the VM; this looks every 2 ms, and the others go on.
  def self.select_io(readers, writers = nil, timeout: nil)
    until_when = timeout && Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while true
      found = IO.select(readers, writers, nil, 0)
      return found if found

      left = until_when ? until_when - Process.clock_gettime(Process::CLOCK_MONOTONIC) : 1
      return nil if left <= 0

      sleep(left < 0.002 ? left : 0.002)
    end
  end
end

if Ractor.main?
  class Ractor
    # What BasicSocket has in a Ractor in place of its own
    module Sockets # :nodoc:
      # picoruby-socket asks this for more bytes and calls wait_readable when there are none yet; but that returns at
      # once while the buffer holds something, so that a line that has come halfway keeps the caller spinning. Here it
      # waits itself, for the descriptor: it answers how many came, 0 at the end, false when the buffer is full.
      private def __rbuf_fill
        while (n = __rbuf_fill_in_c).nil?
          __wait_ready(nil, true)
        end
        n
      end

      # A SIGINT goes to the main Ractor: there is no handler to put in place here.
      private def __install_int_handler = false

      private def __wait_interruptible
        while true
          raise IOError, "closed stream" if closed?

          result = yield
          return result if result

          wait_readable
        end
      end
    end

    # What the class TCPSocket has in a Ractor in place of its own
    module Connects # :nodoc:
      # The descriptor of a new connection. This end's address is rarely asked for: then it waits in C
      def __connect(host, port, local_host, local_port)
        return __connect_in_c(host, port, local_host, local_port) if local_host || local_port

        fd = Ractor.__connect_begin(host, port)
        Ractor.__ready?(fd, true, nil)
        Ractor.__connect_end(fd)
        fd
      end
    end
  end
else
  # mruby-io has no waits of this kind. picoruby-socket gives them to the IO of the main VM, and this to that of a Ractor's
  class IO
    def wait_readable(timeout = nil) = __wait_ready(timeout, true)
    def wait_writable(timeout = nil) = __wait_ready(timeout, false)

    private def __wait_ready(timeout, readable)
      Ractor.__ready?(fileno, !readable, timeout) ? self : nil
    end
  end
end
