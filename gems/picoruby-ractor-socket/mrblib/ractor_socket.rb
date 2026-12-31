# The waits of IO and the sockets, for the VMs of Ractors: only the Ractor that waits stops, also where it shares its
# VM with others. picoruby-socket's own go by Task::Queue and the scheduler of the main VM, which keeps them.
class Ractor
  # Whether fd is ready before `timeout` seconds have passed; nil waits as long as it takes
  def self.__ready?(fd, write, timeout)
    deadline = __deadline(timeout)
    while AGAIN.equal?(found = __wait_fd(fd, write, deadline))
      Task.pass
    end
    found
  end
end

unless Ractor.main?
  class IO
    private def __wait_ready(timeout, readable)
      Ractor.__ready?(fileno, !readable, timeout) ? self : nil
    end

    # One descriptor waits as above, and several are looked at every 2 ms
    def self.select(readers, writers = nil, errors = nil, timeout = nil)
      ends = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout if timeout
      reads, writes = readers.to_a, writers.to_a
      one = (reads + writes)[0] if reads.size + writes.size + errors.to_a.size == 1
      until (found = __select_probe(readers, writers, errors))
        rest = ends - Process.clock_gettime(Process::CLOCK_MONOTONIC) if ends
        break if rest && rest <= 0

        one ? Ractor.__ready?(one.fileno, reads.empty?, rest) : sleep_ms(2)
      end
      found
    end
  end

  class BasicSocket
    # picoruby-socket asks this for more bytes and calls wait_readable when there are none yet; but that returns at
    # once while the buffer holds something, so that a line that has come halfway keeps the caller spinning. Here it
    # waits itself, for the descriptor: it answers how many came, 0 at the end, false when the buffer is full.
    alias __rbuf_fill_now __rbuf_fill
    private def __rbuf_fill
      while (n = __rbuf_fill_now).nil?
        __wait_ready(nil, true)
      end
      n
    end

    # A SIGINT goes to the main Ractor: there is no handler to put in place here.
    private def __wait_interruptible
      while true
        raise IOError, "closed stream" if closed?

        result = yield
        return result if result

        wait_readable
      end
    end
  end

  class TCPServer
    def accept_loop
      while true
        yield accept
      end
    end
  end

  class TCPSocket
    class << self
      alias __connect_waiting __connect

      # The descriptor of a new connection. This end's address is rarely asked for: then it waits in C
      def __connect(host, port, local_host, local_port)
        return __connect_waiting(host, port, local_host, local_port) if local_host || local_port

        fd = Ractor.__connect_begin(host, port)
        Ractor.__ready?(fd, true, nil)
        Ractor.__connect_end(fd)
        fd
      end
    end
  end
end
