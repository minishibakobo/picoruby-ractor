# run.rb TMPDIR: the tests of the gems that this build has, each class in a process of its own
require "picotest"
require "picotest-parallel"
here = File.dirname(File.expand_path(__FILE__))
load "#{here}/report.rb"

gems = File.expand_path("../gems", here)
web = Object.const_defined?(:Picobrick)
tests = Dir.entries(gems).sort.reject { |gem| gem.start_with?(".") || (WEB_GEMS.include?(gem) && !web) }.map { |gem| "#{gems}/#{gem}/test" }
files = tests.flat_map { |dir| Dir.entries(dir).sort.select { |file| file.end_with?("_test.rb") }.map { |file| "#{dir}/#{file}" } }
runner = Picotest::Runner.new(gems, tmpdir: ARGV[0], load_files: ["#{here}/helper.rb"], entries: files)
errors = runner.run_parallel(jobs: 3)
puts "== report"
well = report(runner.instance_variable_get(:@result), web)
exit(errors == 0 && well ? 0 : 1)
