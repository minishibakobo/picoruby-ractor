# picobrick.rb WITH WITHOUT TIMES: the servers of examples/picobrick-ractor on a build with the gem of that example
# (RACTOR_WEB=1) and on one without (RACTOR_WEB=tasks), in turn; the medians as Markdown. The server has cores 0 to 2,
# the client core 3. wrk is needed.
require 'socket'
require 'tmpdir'
builds = { without: ARGV[1], with: ARGV[0] }
times = ARGV[2].to_i
EXAMPLE = File.expand_path('../../examples/picobrick-ractor', __dir__)
DIR = Dir.mktmpdir
at_exit { system('rm', '-r', DIR) }
port = 20_000 + rand(4000)

# What an example does not have: these are to find where Ractors cost more
OWN = {
  'counter.rb' => <<~RUBY, # one number that all requests change
    require "picobrick"
    require "ractor-sharing"
    hits = Ractor::TVar.new(0)
    app = ->(_) { [200, {}, Ractor.atomically { hits.value += 1 }.to_s] }
    (Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server).new(app: app, port: ARGV[0].to_i).start
  RUBY
  'table.rb' => <<~RUBY, # a table in an outer variable: it goes to the Ractor of each connection
    require "picobrick"
    table = Ractor.make_shareable((1..2000).to_h { |i| [i, "name " + i.to_s] })
    app = ->(_) { [200, {}, table[7]] }
    (Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server).new(app: app, port: ARGV[0].to_i).start
  RUBY
  'constant.rb' => <<~RUBY # the same table in a constant
    require "picobrick"
    TABLE = Ractor.make_shareable((1..2000).to_h { |i| [i, "name " + i.to_s] })
    app = ->(_) { [200, {}, TABLE[7]] }
    (Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server).new(app: app, port: ARGV[0].to_i).start
  RUBY
}.freeze
OWN.each { |name, code| File.write("#{DIR}/#{name}", code) }

def serve(bin, file, port, cores)
  command = [bin, "#{OWN[file] ? DIR : EXAMPLE}/#{file}", port.to_s]
  pid = spawn('taskset', '-c', cores, *command, %i[out err] => "#{DIR}/log")
  tries = 0
  begin
    TCPSocket.new('127.0.0.1', port).close
  rescue SystemCallError
    raise "#{command.join(' ')}: #{File.read("#{DIR}/log")[0, 300]}" if (tries += 1) > 500

    sleep 0.02
    retry
  end
  sleep 0.1
  yield pid
ensure
  Process.kill(:KILL, pid)
  Process.wait(pid)
end

def wrk(port, path, connections, close, seconds = 2)
  close = close ? ['-H', 'connection: close'] : []
  text = ''
  3.times do
    text = IO.popen(['taskset', '-c', '3', 'wrk', '-t1', "-c#{connections}", "-d#{seconds}", '--latency', '--timeout', '10', *close, "http://127.0.0.1:#{port}#{path}"], &:read)
    # wrk reads the wall clock: when that is set back meanwhile, the answers on their way look older than the whole run
    break unless seconds < 10 && text =~ /Socket errors: connect 0, read 0, write 0, timeout/

    warn "measured again, for the clock was set back: #{text[/timeout \d+/]}"
  end
  raise text if text =~ /Socket errors|Non-2xx/

  ms = ->(s) { s.to_f * { 'us' => 0.001, 'ms' => 1, 's' => 1000 }[s[/[a-z]+/]] }
  [text[%r{Requests/sec:\s+([\d.]+)}, 1].to_f, *%w[50 99].map { |p| ms.call(text[/^\s+#{p}%\s+(\S+)/, 1]) }]
end

# name, file, path, connections, a connection for each request?, cores
RATES = [
  ['Short response, 32 connections', 'app.rb', '/', 32, false, '0-2'],
  ['Same, as a Rack app (`rack.rb`)', 'rack.rb', '/', 32, false, '0-2'],
  ['Response built as JSON, 32 connections', 'app.rb', '/report', 32, false, '0-2'],
  ['Short response, a new connection for each request, 16 clients', 'app.rb', '/', 16, true, '0-2'],
  ['Short response, a single connection', 'app.rb', '/', 1, false, '0-2'],
  ['Response built as JSON, a single connection', 'app.rb', '/report', 1, false, '0-2'],
  ['Response built as JSON, 32 connections, server on 1 core', 'app.rb', '/report', 32, false, '0'],
  ['All add to one counter (`TVar`), 32 connections', 'counter.rb', '/', 32, false, '0-2'],
  ['A table of 2,000 entries in an outer variable, a new connection for each request, 16 clients', 'table.rb', '/', 16, true, '0-2'],
  ['Same, with the table in a constant', 'constant.rb', '/', 16, true, '0-2']
].freeze

found = Hash.new { |h, k| h[k] = [] }
times.times do
  RATES.each do |name, file, path, connections, close, cores|
    builds.each { |kind, bin| serve(bin, file, port += 1, cores) { found[[name, kind]] << wrk(port, path, connections, close) } }
  end
  [2, 8].each do |others| # one visitor beside others who have it compute
    builds.each do |kind, bin|
      serve(bin, 'app.rb', port += 1, '0-2') do
        busy = spawn('taskset', '-c', '3', 'wrk', '-t1', "-c#{others}", '-d4', '--timeout', '20', "http://127.0.0.1:#{port}/primes", out: File::NULL)
        sleep 0.5
        found[[others, kind]] << wrk(port, '/', 1, false)
        Process.wait(busy)
      end
    end
  end
  builds.each do |kind, bin|
    serve(bin, 'app.rb', port += 1, '0-2') do |pid|
      pss = -> { File.read("/proc/#{pid}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i / 1024.0 }
      few = pss.call
      open = Array.new(500) { sleep 0.005; TCPSocket.new('127.0.0.1', port) } # not faster than picobrick alone takes them
      sleep 0.5
      found[[:memory, kind]] << [few, pss.call]
      open.each(&:close)
    end
  end
end

shown = ->(x) { x >= 100 ? x.round.to_s.gsub(/(?<=\d)(?=(\d{3})+$)/, ',') : x.round(x >= 10 ? 1 : 2).to_s }
cell = lambda do |key, i|
  all = found[key].map { |row| row[i] }.sort
  "#{shown.call(all[all.size / 2])} (#{shown.call(all[0])}–#{shown.call(all[-1])})"
end
puts '| Requests per second | picobrick alone | With this gem |', '|---|---|---|'
RATES.each { |name, *| puts "| #{name} | #{cell.call([name, :without], 0)} | #{cell.call([name, :with], 0)} |" }
puts '', '| Wait for a short response next to clients that ask for heavy computation (ms) | picobrick alone | With this gem |', '|---|---|---|'
[2, 8].each { |n| ['median', 'slowest 1%'].each_with_index { |w, i| puts "| #{n} of them, #{w} | #{cell.call([n, :without], i + 1)} | #{cell.call([n, :with], i + 1)} |" } }
puts '', '| Memory (PSS, MB) | picobrick alone | With this gem |', '|---|---|---|'
['Right after the start', 'With 500 waiting connections'].each_with_index { |w, i| puts "| #{w} | #{cell.call([:memory, :without], i)} | #{cell.call([:memory, :with], i)} |" }
