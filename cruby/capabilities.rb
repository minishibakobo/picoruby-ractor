# ruby capabilities.rb > cruby.json: the list of this CRuby, in the form of the ractor_capabilities.json that a build
# of PicoRuby writes. Nothing is read from its sources: each behaviour is what its probe does here.
require 'json'
require_relative '../test/probe'
require_relative 'ractor_supports'

RUBY = [RbConfig.ruby, '-W0'].freeze
probe = Probe.new(RUBY)

def each_parallel(list)
  queue, done = list.each_with_index.to_a, []
  4.times.map { Thread.new { while (item, i = queue.shift); done[i] = yield(item); end } }.each(&:join)
  list.zip(done).to_h
end

names = global_variables.map(&:to_s).grep(/\A\$(?:[a-zA-Z_]\w*|[^\w-]|-\w)\z/)
fork = probe.run('Ractor.new { Process.wait(fork { exit! }) }.value; puts "ok"').first == 'ok'
puts JSON.pretty_generate(
  schema: 1,
  target: "cruby-#{RUBY_VERSION[/\A\d+\.\d+/]}",
  engine: 'ruby',
  settings: { vms: 0, heap: 0, share: :frozen, threads: true },
  features: Ractor::SUPPORTED_FEATURES.sort.to_h { |name| [name, true] },
  behaviours: each_parallel(RactorCapabilities::BEHAVIOURS) { |b| probe.outcome(b).first }.transform_keys(&:id),
  ractor_kb: 40, # one that waits, measured as for PicoRuby
  own_globals: each_parallel(names) { |name| probe.run("puts Ractor.new { #{name}; :read }.value").first }
    .select { |_, line| line == 'read' }.keys.sort,
  closed: false, # a constant that is not in the list may come from any gem
  constants: [],
  raises: fork ? {} : { Process: ['fork'] },
  kernel_raises: fork ? [] : ['fork']
)
