# http_table.rb OUT: the medians of http_run.rb's lines, with the least and the most, as Markdown
require "json"
rows = File.readlines(ARGV[0]).map { |l| JSON.parse(l) }
f = ->(x) { x >= 100 ? x.round.to_s.gsub(/(?<=\d)(?=(\d{3})+$)/, ",") : x.round(x >= 10 ? 1 : 2).to_s }
rows.group_by { |r| [r["kind"], r["work"], r["c"]] }.each do |(_, work, c), part|
  puts "\n**HTTP: #{work}, #{c} connections**\n\n| Shape | Requests/s (range) | p50 ms (range) | p99 ms (range) | PSS MB | Runs measured | Errors |\n|---|---|---|---|---|---|---|"
  part.group_by { |r| r["shape"] }.each do |shape, all|
    ok = all.reject { |r| r["failed"] }
    cell = lambda do |k, by = 1.0|
      v = ok.map { |r| r[k] / by }.sort
      v.empty? ? "—" : k == "pss_kb" ? f.(v[v.size / 2]) : "#{f.(v[v.size / 2])} (#{f.(v[0])}–#{f.(v[-1])})"
    end
    puts "| #{shape} | #{cell.("rps")} | #{cell.("p50")} | #{cell.("p99")} | #{cell.("pss_kb", 1024)} | #{ok.size}/#{all.size} | #{ok.count { |r| r["errors"] || r["bad"] }} |"
  end
end
