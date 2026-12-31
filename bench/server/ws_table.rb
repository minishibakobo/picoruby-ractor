# ws_table.rb OUT: the medians of ws_run.rb's lines, with the least and the most, as Markdown
require "json"
rows = File.readlines(ARGV[0]).map { |l| JSON.parse(l) }
f = ->(x) { x >= 100 ? x.round.to_s.gsub(/(?<=\d)(?=(\d{3})+$)/, ",") : x.round(x >= 10 ? 1 : 2).to_s }
rows.group_by { |r| [r["work"], r["c"]] }.each do |(work, c), part|
  room = work.include?("room")
  puts "\n**#{work} (#{c} connections)**\n\n| Shape | #{room ? "Delivered/s" : "Messages/s"} (range) | p50 ms (range) | p99 ms (range) | #{"Last member p50 ms | " if room}PSS MB | Runs measured |\n|---|---|---|---|#{"---|" if room}---|---|"
  part.group_by { |r| r["shape"] }.sort_by { |s, _| s.start_with?("P") ? 0 : 1 }.each do |shape, all|
    ok = all.reject { |r| r["failed"] }
    mid = ->(k) { v = ok.map { |r| r[k] }.sort; [v[v.size / 2], v[0], v[-1]] }
    cell = ->(k) { a, b, d = mid.(k); "#{f.(a)} (#{f.(b)}–#{f.(d)})" }
    puts "| #{shape} | #{cell.("rps")} | #{cell.("p50")} | #{cell.("p99")} | #{"#{f.(mid.("last50")[0])} | " if room}#{f.(mid.("pss_kb")[0] / 1024.0)} | #{ok.size}/#{all.size} |"
  end
end
