# run.rb TMPDIR: the tests of the gems that this build has, each class in a process of its own
require "picotest"
require "picotest-parallel"
here = File.dirname(File.expand_path(__FILE__))
load "#{here}/report.rb"

root = File.expand_path("..", here)
web = Object.const_defined?(:Picobrick)
gems = Dir.entries("#{root}/gems").sort.reject { |gem| gem.start_with?(".") }.map { |gem| "gems/#{gem}" } + ["examples/picobrick-ractor"]
tests = (web ? gems : gems - WEB_GEMS).map { |gem| "#{root}/#{gem}/test" }
files = tests.flat_map { |dir| Dir.entries(dir).sort.select { |file| file.end_with?("_test.rb") }.map { |file| "#{dir}/#{file}" } }
runner = Picotest::Runner.new(root, tmpdir: ARGV[0], load_files: ["#{here}/helper.rb"], entries: files)
errors = runner.run_parallel(jobs: 3)
puts "== report"
well = report(runner.instance_variable_get(:@result), web)
exit(errors == 0 && well ? 0 : 1)
