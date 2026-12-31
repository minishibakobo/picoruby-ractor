# http_run.rb PICORUBY OUT TIMES [more]: every shape and work, in turn; a JSON line for each run goes to OUT. The server
# has cores 0 to 2, the clients core 3. PICORUBY is a build with RACTOR_WEB=1; wrk is needed.
require "json"
require "socket"
pico, out, times, only = ARGV
HERE = __dir__
def pss(pid) = File.read("/proc/#{pid}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i
def ms(text)
  n = text.to_f
  text.end_with?("us") ? n / 1000 : text.end_with?("ms") ? n : n * 1000
end

def server(pico, file, *args, port)
  log = "/tmp/shapes-#{port}.log"
  pid = spawn("taskset", "-c", "0-2", pico, "#{HERE}/#{file}", *args, port.to_s, out: log, err: log)
  tries = 0
  begin
    TCPSocket.new("127.0.0.1", port).close
  rescue SystemCallError
    raise "did not start: #{File.read(log)[0, 300]}" if (tries += 1) > 500

    sleep 0.02
    retry
  end
  sleep 0.1
  peak = 0
  watch = Thread.new { loop { peak = [peak, (pss(pid) rescue 0)].max; sleep 0.1 } }
  row = yield
  watch.kill
  row.merge("pss_kb" => peak, "said" => File.read(log)[0, 200])
rescue StandardError => e
  { "failed" => e.message[0, 300] }
ensure
  Process.kill(:KILL, pid) rescue nil
  Process.wait(pid) rescue nil
end

# A client on core 3, for LIMIT seconds at most: one that hangs is a row with "failed", and the rest go on.
LIMIT = 20
def client(*command)
  text = IO.popen(["taskset", "-c", "3", "timeout", "-k", "2", LIMIT.to_s, *command], &:read)
  raise "no result within #{LIMIT} s" if [124, 137].include?($?.exitstatus)
  raise "the client failed" unless $?.success?

  text
end

def wrk(port, connections, close)
  text = client("wrk", "-t1", "-c#{connections}", "-d2", "--latency", "--timeout", "10",
                   *(close ? ["-H", "connection: close"] : []), "http://127.0.0.1:#{port}/x")
  { "rps" => text[/Requests\/sec:\s+([\d.]+)/, 1].to_f, "p50" => ms(text[/^\s+50%\s+(\S+)/, 1].to_s), "p99" => ms(text[/^\s+99%\s+(\S+)/, 1].to_s),
    "errors" => text[/Socket errors: (.*)/, 1], "bad" => text[/Non-2xx.*: (\d+)/, 1] }
end

MORE = only == "more" # only the two shapes that say why the others are as they are
port = 20_000 + rand(4000)
write = ->(row) { File.write(out, "#{JSON.generate(row)}\n", mode: "a") }
times.to_i.times do |i|
  %w[ok json 100 1000 5000].each do |work|
    (MORE ? %w[awake spread] : %w[task conn accept work stages]).each do |shape|
      [32, 1].each do |c| # with one connection nothing runs beside: the time is that of the way through
        row = server(pico, "http.rb", shape, work, port += 1) { wrk(port, c, false) }
        write.({ "kind" => "http", "shape" => shape, "work" => work, "c" => c, "i" => i }.merge(row))
      end
    end
  end
  (MORE ? [] : %w[task conn accept]).each do |shape| # a connection for each request
    row = server(pico, "http.rb", shape, "ok", port += 1) { wrk(port, 16, true) }
    write.({ "kind" => "http", "shape" => shape, "work" => "ok, closed each time", "c" => 16, "i" => i }.merge(row))
  end
end
File.write("#{out}.end", "end\n")
