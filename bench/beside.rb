# Several builds of PicoRuby beside each other, in turn, on the machine that it runs on: Linux or a Mac. Medians (least to
# most) as Markdown. What the cases after "keep" do is in bench/many_small.rb. The first ones need builds with RACTOR_WEB=1, and wrk.
#   ruby bench/beside.rb [-n TIMES] [-c CASE,CASE] NAME=PICORUBY ...
#   ruby bench/beside.rb before=../picoruby/build/before/bin/picoruby now=../picoruby/build/web/bin/picoruby
#
# On Linux the server has the cores 0 to 2 and the client core 3, and memory is the PSS. A Mac can not give out cores, and
# memory is the RSS there.
require 'socket'
require 'tmpdir'

times = 5
cases = %w[new constant outer keep trip pair spawn inner memory]
builds = {}
until ARGV.empty?
  case a = ARGV.shift
  when '-n' then times = ARGV.shift.to_i
  when '-c' then cases = ARGV.shift.split(',')
  else name, file = a.split('=', 2); builds[name] = File.expand_path(file)
  end
end
builds.each_value { |file| abort "#{file} is not there" unless File.executable?(file) }

SERVER = '(Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server).new(app: app, port: ARGV[0].to_i).start'
ROWS = 'Ractor.make_shareable((1..2000).to_h { |i| [i, "name " + i.to_s] })'
# what it is, connections, a new connection for each request?, the app
WEB = {
  'new' => ['requests/s, a new connection for each, 16 clients', 16, true, 'app = ->(_) { [200, {}, "hello"] }'],
  'constant' => ['same, with a table of 2,000 entries in a constant', 16, true, "TABLE = #{ROWS}\napp = ->(_) { [200, {}, TABLE[7]] }"],
  'outer' => ['same, with the table in an outer variable', 16, true, "table = #{ROWS}\napp = ->(_) { [200, {}, table[7]] }"],
  'keep' => ['requests/s, 32 connections kept open', 32, false, 'app = ->(_) { [200, {}, "hello"] }']
}.freeze
SMALL = {
  'trip' => 'main to a Ractor and back (µs)', 'pair' => 'Ractor to Ractor and back (µs)', 'spawn' => 'new + value in the main Ractor (µs)',
  'inner' => 'new + value in a Ractor (µs)', 'memory' => '4 Ractors that take much memory (ms)'
}.freeze
LINUX = RUBY_PLATFORM.include?('linux')
on = ->(cores) { LINUX ? ['taskset', '-c', cores] : [] }
memory = lambda do |pid|
  kb = LINUX ? File.read("/proc/#{pid}/smaps_rollup")[/^Pss:\s+(\d+)/, 1] : IO.popen(['ps', '-o', 'rss=', '-p', pid.to_s], &:read)
  kb.to_i / 1024.0
end
found = Hash.new { |h, k| h[k] = [] }
port = 20_000 + rand(9000)

Dir.mktmpdir do |dir|
  WEB.each { |name, row| File.write("#{dir}/#{name}.rb", "require \"picobrick\"\n#{row[3]}\n#{SERVER}\n") }
  web = lambda do |bin, name|
    text, mb = nil
    what, connections, close = WEB.fetch(name)
    pid = spawn(*on['0-2'], bin, "#{dir}/#{name}.rb", (port += 1).to_s, %i[out err] => "#{dir}/log")
    begin
      tries = 0
      begin
        TCPSocket.new('127.0.0.1', port).close
      rescue SystemCallError
        raise "the server did not start: #{File.read("#{dir}/log")[0, 300]}" if (tries += 1) > 250

        sleep 0.02
        retry
      end
      sleep 0.1
      header = close ? ['-H', 'connection: close'] : []
      text = IO.popen([*on['3'], 'wrk', '-t1', "-c#{connections}", '-d2', *header, "http://127.0.0.1:#{port}/"], &:read)
      warn "#{name}: #{text[/Socket errors.*|Non-2xx.*/]}" if text.match?(/Socket errors|Non-2xx/)
      mb = memory[pid]
    ensure
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
    { what => text[%r{Requests/sec:\s+([\d.]+)}, 1].to_f, 'memory after it (MB)' => mb }
  end

  times.times do |n|
    cases.each do |name|
      (n.odd? ? builds.to_a.reverse : builds.to_a).each do |build, bin|
        if WEB[name]
          web[bin, name].each { |what, x| found[[name, what, build]] << x }
        else
          out = IO.popen([bin, "#{__dir__}/many_small.rb", name], &:read)
          raise "#{build} #{name}: #{out}" unless out.match?(/\A[\d.]+\n\z/)

          found[[name, SMALL.fetch(name), build]] << out.to_f
        end
      end
    end
  end
end

shown = ->(x) { x >= 100 ? x.round.to_s.gsub(/(?<=\d)(?=(\d{3})+$)/, ',') : x.round(1).to_s }
puts "| | #{builds.keys.join(' | ')} |", "|---|#{'---|' * builds.size}"
found.keys.map { |k| k[0, 2] }.uniq.each do |key|
  cells = builds.keys.map { |b| all = found[[*key, b]].sort; "#{shown[all[all.size / 2]]} (#{shown[all[0]]}–#{shown[all[-1]]})" }
  puts "| #{key[1]} | #{cells.join(' | ')} |"
end
