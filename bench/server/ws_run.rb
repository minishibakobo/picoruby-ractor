# ws_run.rb PICORUBY CRUBY OUT TIMES: every scene of ws.rb in turn, on both; a JSON line for each run goes to OUT, which
# ws_table.rb reads. The server has cores 0 to 2, the client core 3. A run that hangs is a row with "failed". gcc is needed.
require "json"
pico, cruby, out, times = ARGV
HERE = __dir__
LIMIT = 20
CLIENT = "/tmp/ws_client-#{$$}"
system("gcc", "-O2", "-o", CLIENT, "#{HERE}/ws_client.c") or abort "no client"
at_exit { File.delete(CLIENT) rescue nil }
def pss(pid) = File.read("/proc/#{pid}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i
# asks the kernel: a connection to try it with would be taken for a member of the first room
def listens?(port) = File.foreach("/proc/net/tcp").any? { |l| l =~ /^\s*\d+: \h+:#{format("%04X", port)} \h+:\h+ 0A / }

def run(ruby, kind, way, us, port, members, count, every, size)
  log = "/tmp/ws-#{port}.log"
  pid = spawn("taskset", "-c", "0-2", ruby, "#{HERE}/ws.rb", kind, way, us.to_s, port.to_s, members.to_s, out: log, err: log)
  500.times { listens?(port) ? break : sleep(0.02) }
  raise "did not start: #{File.read(log)[0, 300]}" unless listens?(port)

  sleep 0.1
  peak = 0
  watch = Thread.new { loop { peak = [peak, (pss(pid) rescue 0)].max; sleep 0.1 } }
  text = IO.popen(["taskset", "-c", "3", "timeout", "-k", "2", LIMIT.to_s, CLIENT, port.to_s, kind, count.to_s, "2", every.to_s,
                   size.to_s, members.to_s, err: %i[child out]], &:read)
  code = $?.exitstatus
  watch.kill
  raise "no result within #{LIMIT} s" if [124, 137].include?(code)
  raise "the client failed: #{text[0, 200]} #{File.read(log)[0, 200]}" unless code == 0

  text.scan(/^(\w+) ([\d.]+)$/).to_h { |k, v| [k, v.to_f] }.merge("pss_kb" => peak, "said" => nil, "messages" => text[/^said ([\d.]+)/, 1].to_f, "log" => File.read(log)[0, 200])
rescue StandardError => e
  { "failed" => e.message[0, 400] }
ensure
  Process.kill(:KILL, pid) rescue nil
  Process.wait(pid) rescue nil
  File.delete(log) rescue nil
end

# The times between are no multiples of 4 ms, PicoRuby's tick: else all messages of a run come at the same point of it.
SCENES = [ # name, kind, connections, members, ms between, us of computing, bytes
  ["quiet, lines", "line", 500, 1, 1003, 0, 40], ["quiet", "ws", 500, 1, 1003, 0, 40],
  ["chat, lines", "line", 50, 1, 0, 0, 40], ["chat", "ws", 50, 1, 0, 0, 40], ["chat, 1000 bytes", "ws", 50, 1, 0, 0, 1000],
  ["chat, 100 us", "ws", 50, 1, 0, 100, 40], ["chat, 1000 us", "ws", 50, 1, 0, 1000, 40],
  ["a room of 50, every 103 ms", "room", 50, 50, 103, 0, 40], ["a room of 500, every 207 ms", "room", 500, 500, 207, 0, 40],
  ["a room of 50, at once", "room", 50, 50, 0, 0, 40], ["20 rooms of 10, at once", "room", 200, 10, 0, 0, 40],
  ["20 rooms of 10, 100 us", "room", 200, 10, 0, 100, 40], ["20 rooms of 10, 1000 us", "room", 200, 10, 0, 1000, 40]
].freeze
port = 20_000 + rand(4000)
times.to_i.times do |i|
  SCENES.each do |name, kind, count, members, every, us, size|
    (kind == "room" ? %w[task fiber ractor room] : %w[task fiber ractor]).each do |way|
      { "PicoRuby" => pico, "CRuby" => cruby }.each do |on, ruby|
        row = { "kind" => "ws", "shape" => "#{on} #{way}", "work" => name, "c" => count, "i" => i }
        File.write(out, "#{JSON.generate(row.merge(run(ruby, kind, way, us, port += 1, members, count, every, size)))}\n", mode: "a")
      end
    end
  end
end
File.write("#{out}.end", "end\n")
