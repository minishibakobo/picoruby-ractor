# ruby bench/worth/run.rb PICORUBY [TIMES] [SAMPLE,..]: bench/worth/samples.rb in every way, each in a process of its own.
# Time in ms as the program says it, memory as the largest PSS of it and its children, medians.
require "socket"
require "json"
me = File.expand_path(ARGV[0])
times = (ARGV[1] || 5).to_i
only = ARGV[2]&.split(",")
file = "#{__dir__}/samples.rb"

rows = (1..60).map { |i| { "id" => i, "name" => "user number #{i}", "tags" => ["a", "b#{i}"] } }
body = JSON.generate({ "rows" => rows })
upstream = TCPServer.new("127.0.0.1", 0)
upstream.listen(256)
Thread.new { loop { s = upstream.accept; Thread.new { s.gets("\r\n\r\n"); sleep 0.05; s.write("HTTP/1.0 200 OK\r\n\r\n"); s.write(body); s.close } } }

srand(1)
File.open("/tmp/worth-access.jsonl", "w") do |f|
  40_000.times { |i| f.puts JSON.generate({ "time" => 1_798_000_000 + i, "path" => "/items/#{rand(200)}", "status" => rand(50) == 0 ? 500 : 200, "bytes" => rand(20_000), "ms" => rand(300) / 10.0, "agent" => "browser #{rand(9)}" }) }
end

def children(pid) = [pid, *File.read("/proc/#{pid}/task/#{pid}/children").split.flat_map { |c| children(c.to_i) }] rescue []
def pss(pid) = children(pid).sum { |c| File.read("/proc/#{c}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i rescue 0 }
median = ->(l) { l.sort[l.size / 2] }

port = upstream.addr[1]
plan = {
  "logs" => %w[one task ractor ractor-lines ractor-bundles process].map { |w| [w] },
  "fetch, light" => %w[one task ractor process].map { |w| [w, port, 1] },
  "fetch, heavy" => %w[one task ractor process].map { |w| [w, port, 20] },
  "beside" => %w[one task ractor].map { |w| [w] },
  "workers" => %w[one task ractor process].map { |w| [w] },
  "heap" => %w[small one ractor].map { |w| [w] }
}
plan.each do |name, ways|
  sample = name[/\w+/]
  next if only && !only.include?(sample)

  puts "", "#{name}"
  answers = []
  ways.each do |way, *args|
    ms, mem, said = [], [], nil
    times.times do
      io = IO.popen({ "ME" => me }, [me, file, sample, way, *args.map(&:to_s)], err: [:child, :out])
      peak = 0
      watch = Thread.new { loop { peak = [peak, pss(io.pid)].max; sleep 0.02 } }
      out = io.read
      watch.kill
      io.close
      abort "#{name} #{way}: #{out}" unless $?.success? && out =~ /\A([\d.]+) (.*)/
      ms << $1.to_f
      said = $2
      mem << peak
    end
    answers << said unless sample == "beside"
    puts format("  %-13s %8.1f ms (%.0f-%.0f)  %6.1f MB  %s", way, median.(ms), *ms.minmax, median.(mem) / 1024.0, said)
  end
  puts "  THE ANSWERS DIFFER: #{answers.inspect}" if answers.uniq.size > 1 && sample != "workers"
end
