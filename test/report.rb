# For run.rb, on PicoRuby, and each.rb, on CRuby.

# The gems with tests that only a build with RACTOR_WEB=1 has
WEB_GEMS = %w[gems/picoruby-ractor-socket examples/picobrick-ractor].freeze

# Prints what the tests came to, and answers whether all is well.
# results: what picotest counted in each class; web: whether the build has the WEB_GEMS
def report(results, web)
  all = { passed: 0, skipped: 0, failed: 0 }
  notes = []
  results.keys.sort.each do |name|
    r = results[name]
    wrong = r["failures"].map { |e| [e["method"], e["error_message"]] } + r["exceptions"].map { |e| [e["method"], e["raise_message"]] }
    methods = wrong.map { |method, _| method }.uniq.size
    counts = { passed: r["tests"].to_i - r["skipped"].size - methods, skipped: r["skipped"].size, failed: methods + r["crashes"].size }
    counts.each { |kind, n| all[kind] += n }
    puts "#{name}: #{counts.map { |kind, n| "#{n} #{kind}" }.join(", ")} (#{r["success_count"]} checks)"
    r["skipped"].sort_by { |e| e["method"] }.each { |e| notes << "skipped #{name}##{e["method"]}: #{e["reason"]}" }
    wrong.each { |method, why| notes << "FAILED #{name}##{method}: #{why}" }
    r["crashes"].each { |why| notes << "FAILED #{name}: #{why}" }
  end
  notes.each { |note| puts note }
  puts "not in this build: the tests of #{WEB_GEMS.join(" and ")} (RACTOR_WEB=1)" unless web
  puts "#{all.values.sum} tests: #{all.map { |kind, n| "#{n} #{kind}" }.join(", ")}"
  all[:failed] == 0 && all.values.sum > 0
end
