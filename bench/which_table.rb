# which_table.rb OUT: the medians (least..most) of what which_run.sh wrote, a table for each case and Ruby
all = Hash.new { |h, k| h[k] = Hash.new { |g, l| g[l] = Hash.new { |f, m| f[m] = [] } } }
Dir["#{ARGV[0]}/*.*.*.*"].each do |file|
  ruby, name, way, = File.basename(file).split(".")
  File.foreach(file) { |l| all["#{name}, #{ruby}"][way][$1] << $2.to_f if l =~ /\A(\w+) (-?[\d.]+)\Z/ }
end
f = ->(x) { x.abs >= 100 ? x.round.to_s : x.abs >= 10 ? x.round(1).to_s : x.round(2).to_s }
all.sort.each do |title, ways|
  keys = ways.values.flat_map(&:keys).uniq
  keys.sort_by! { |k| k.to_i } if keys.all? { |k| k =~ /\A\d+us\z/ }
  puts "", "### #{title}", "", "| | #{keys.join(' | ')} |", "|---|#{'---|' * keys.size}"
  ways.each do |way, by|
    puts "| #{way} | #{keys.map { |k| v = by[k].sort; v.empty? ? '-' : "#{f[v[v.size / 2]]} (#{f[v[0]]}..#{f[v[-1]]})" }.join(' | ')} |"
  end
end
puts "", "n = #{all.values.flat_map { |w| w.values.flat_map { |b| b.values.map(&:size) } }.minmax.join('..')}"
puts File.exist?("#{ARGV[0]}/failed") ? File.read("#{ARGV[0]}/failed").lines.tally.keys.first(30) : "no run failed"
