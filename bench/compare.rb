# Runs many.rb on several Rubies and prints a table for each case: median (least..most).
#   ruby bench/compare.rb [-n TIMES] [-c 'wait 100,jobs 10 20000'] NAME=COMMAND ...
#   ruby bench/compare.rb cruby='/opt/ruby/bin/ruby -W0' A=build/ractor/bin/picoruby
require 'open3'
require 'timeout'

times = 5
cases = ['idle', 'spawn 300', 'trip 5000'] +
        [1, 10, 100, 1000].map { |n| "wait #{n}" } +
        [4, 100, 1000].map { |n| "jobs #{n} 20000" } +
        ['busy 10 2', 'busy 10 8']
rubies = {}
until ARGV.empty?
  case a = ARGV.shift
  when '-n' then times = ARGV.shift.to_i
  when '-c' then cases = ARGV.shift.split(',')
  else name, cmd = a.split('=', 2); rubies[name] = cmd.split
  end
end

def run(cmd)
  Open3.popen2e(*cmd, pgroup: true) do |i, o, t|
    i.close
    begin
      Timeout.timeout(60) { text = o.read; [text, t.value] }
    rescue Timeout::Error
      Process.kill(:KILL, -t.pid)
      ['', :timeout]
    end
  end
end

many = File.join(__dir__, 'many.rb')
cases.each do |c|
  rows = Hash.new { |h, k| h[k] = Hash.new { |g, r| g[r] = [] } }
  ends = Hash.new { |h, k| h[k] = [] }
  # the Rubies take turns, so that a busy moment of the machine does not hit only one
  times.times do
    rubies.each do |name, cmd|
      text, status = run([*cmd, many, *c.split])
      text.scan(/^(\w+) ([\d.]+)$/) { |k, v| rows[k][name] << v.to_f }
      next if status != :timeout && status.success?
      how = status == :timeout ? 'timeout 60 s' : status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
      ends[name] << "#{how} #{text.lines.grep_v(/^\w+ [\d.]+$/).last(1).join.strip[0, 160]}"
    end
  end
  if c.start_with?('wait')
    n = c.split[1].to_f
    rubies.each_key do |r|
      rows['waiting_pss_kb'][r].zip(rows['before_pss_kb'][r]) { |w, b| rows['EACH_pss_kb'][r] << (w - b) / n if b }
    end
  end
  puts "\n### #{c}\n\n| | #{rubies.keys.join(' | ')} |\n|---|#{'---|' * rubies.size}"
  rows.each do |k, by|
    cells = rubies.keys.map do |r|
      v = by[r].sort
      f = ->(x) { x >= 100 ? x.round.to_s : x.round(1).to_s }
      v.empty? ? '-' : "#{f[v[v.size / 2]]} (#{f[v[0]]}..#{f[v[-1]]})"
    end
    puts "| #{k} | #{cells.join(' | ')} |"
  end
  ends.each { |r, e| puts "", "#{r}: #{e.size} of #{times} runs failed: #{e.uniq.join('; ')}" }
  $stdout.flush
end
