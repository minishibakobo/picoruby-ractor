# Runs on CRuby and on PicoRuby: one line for each probe, to be compared.
require "ractor" if RUBY_ENGINE != "ruby"
class Pt; attr_accessor :x; def initialize(x) = @x = x; def ==(o) = o.is_a?(Pt) && x == o.x; end
class CV; @@s = "s".freeze; @@u = "u".dup; def self.s = @@s; def self.u = @@u; def self.w = @@s = 1; end
class IV; @s = 1; @u = "u".dup; class << self; attr_accessor :u; end; def self.s = @s; def self.uu = @u; def self.w = @s = 2; end
module Mo; def self.hi = 1; end
BAD = "bad".dup
$gv = 1
def show(e) = "#{e.class}: #{e.message}#{e.respond_to?(:cause) && e.cause ? " <- #{show(e.cause)}" : ""}"
def clean(s) = s.gsub(/0x[0-9a-f]+/, "0x").gsub(/#\d+/, "#N").gsub(/id:\d+/, "id:N").gsub(/[^ ]*\.rb:\d+/, "F:L")
ONLY = ARGV[0]
def pr(name)
  return unless name == ONLY
  v = begin; yield.inspect; rescue StandardError, NotImplementedError => e; show(e); end
  puts "#{name} => #{clean(v)}"
end
def quiet = Ractor.new { nil }
pr("new no block") { Ractor.new }
pr("new name int") { Ractor.new(name: 1) {} }
pr("new unknown kw") { Ractor.new(foo: 1) { |x| x }.value }
pr("new nil name") { r = Ractor.new(name: nil) {}; r.join; r.name }
pr("new method sum") { Ractor.new(1, 2) { |a| a }.value }
pr("allocate") { Ractor.allocate }
pr("dup") { quiet.join.dup }
pr("clone") { quiet.join.clone }
pr("port allocate") { Ractor::Port.allocate }
pr("port new arg") { Ractor::Port.new(1) }
pr("inspect") { r = quiet; r.join; r.inspect }
pr("inspect named") { r = Ractor.new(name: "n") {}; r.join; r.to_s }
pr("main inspect") { Ractor.main.inspect }
pr("current") { Ractor.current == Ractor.main }
pr("port inspect") { Ractor::Port.new.inspect }
pr("alive") { r = quiet; r.join; r.alive? }
pr("join ret") { r = quiet; r.join.equal?(r) }
pr("join twice") { r = quiet; r.join; r.join.equal?(r) }
pr("join self") { Ractor.current.join }
pr("value self") { Ractor.new { Ractor.current.value }.value }
pr("value twice") { r = quiet; r.value; r.value }
pr("value twice err") { r = Ractor.new { raise "a" }; (r.value rescue 0); r.value }
pr("join value") { r = Ractor.new { 3 }; r.join; r.value }
pr("value other") { r = Ractor.new { 3 }; r.value; Ractor.new(r) { |x| x.value }.value }
pr("join other") { r = Ractor.new { 3 }; Ractor.new(r) { |x| x.join; :ok }.value }
pr("raise str") { Ractor.new { raise "boom" }.value }
pr("join twice err") { r = Ractor.new { raise "a" }; (r.join rescue 0); r.join }
pr("join err value") { r = Ractor.new { raise "a" }; (r.join rescue 0); r.value }
pr("raise join") { Ractor.new { raise ArgumentError, "boom" }.join }
pr("remote ractor") { r = Ractor.new { raise "x" }; begin; r.value; rescue => e; e.ractor.equal?(r); end }
pr("ancestors") { [Ractor::Error, Ractor::RemoteError, Ractor::IsolationError, Ractor::MovedError, Ractor::ClosedError, Ractor::UnsafeError].map { |c| c.superclass } }
pr("moved superclass") { Ractor::MovedObject.superclass }
pr("send ret") { r = Ractor.new { Ractor.receive }; r.send(1).equal?(r) }
pr("<< ret") { r = Ractor.new { Ractor.receive }; (r << 1).equal?(r) }
pr("send no arg") { Ractor.current.send }
pr("send ended") { r = quiet; r.join; r.send(1) }
pr("send unknown kw") { Ractor.current.default_port.send(1, foo: 1) }
pr("port send ret") { p = Ractor::Port.new; [p.send(1).equal?(p), (p << 1).equal?(p)] }
pr("port close ret") { p = Ractor::Port.new; [p.close, p.close] }
pr("ractor close") { Ractor.new { Ractor.current.close; begin; Ractor.receive; rescue => e; show(e); end }.value }
pr("closed? ") { p = Ractor::Port.new; a = p.closed?; p.close; [a, p.closed?] }
pr("recv closed") { p = Ractor::Port.new; p.close; p.receive }
pr("send closed") { p = Ractor::Port.new; p.close; p.send 1 }
pr("recv closed with queue") { p = Ractor::Port.new; p << 1 << 2; p.close; [p.receive, p.receive, (p.receive rescue show($!))] }
pr("loop ends on closed") { p = Ractor::Port.new; p << 1; p.close; n = 0; loop { n += p.receive }; n }
pr("other recv") { Ractor.new(Ractor::Port.new) { |p| p.receive }.value }
pr("other close") { Ractor.new(Ractor::Port.new) { |p| p.close }.value }
pr("other default recv") { r = Ractor.new { Ractor.receive }; begin; r.default_port.receive; ensure; r << 1; end }
pr("other ractor close") { r = Ractor.new { Ractor.receive }; begin; r.close; ensure; r << 1; end }
pr("timeout 0") { Ractor.receive(timeout: 0) }
pr("timeout float") { Ractor.receive(timeout: 0.01) }
pr("timeout nil given") { Ractor.current.send(5); Ractor.receive(timeout: nil) }
pr("timeout neg") { Ractor.receive(timeout: -1) }
pr("timeout str") { Ractor.receive(timeout: "1") }
pr("timeout has msg") { Ractor.current.send(5); Ractor.receive(timeout: 0) }
pr("port timeout") { Ractor::Port.new.receive(timeout: 0.01) }
pr("recv alias") { Ractor.current.send(6); Ractor.recv(timeout: 0) }
pr("private receive") { Ractor.current.receive }
pr("private recv in") { r = Ractor.new { [receive, recv] }; r << 1 << 2; r.value }
pr("select none") { Ractor.select }
pr("select bad") { Ractor.select(1) }
pr("select timeout") { Ractor.select(Ractor::Port.new, timeout: 0.01) }
pr("select timeout 0") { Ractor.select(Ractor::Port.new, timeout: 0) }
pr("select timeout neg") { Ractor.select(Ractor::Port.new, timeout: -1) }
pr("select ractor timeout") { r = Ractor.new { Ractor.receive }; begin; Ractor.select(r, timeout: 0.01); ensure; r << 1; end }
pr("select ractor") { r = Ractor.new { 7 }; x, v = Ractor.select(r); [x.equal?(r), v] }
pr("select ractor err") { Ractor.select(Ractor.new { raise "z" }) }
pr("select port") { p = Ractor::Port.new; p << 1; x, v = Ractor.select(p); [x.equal?(p), v] }
pr("select closed") { p = Ractor::Port.new; p.close; Ractor.select(p) }
pr("select one closed, one ready") { a = Ractor::Port.new; b = Ractor::Port.new; b << 1; a.close; begin; Ractor.select(b, a); rescue => e; [show(e), b.receive]; end }
pr("select closed with queue") { a = Ractor::Port.new; a << 3; a.close; Ractor.select(a)[1] }
pr("select dup") { p = Ractor::Port.new; p << 1; Ractor.select(p, p)[1] }
pr("select other port") { Ractor.new(Ractor::Port.new) { |p| Ractor.select(p) }.value }
pr("select order") { a = Ractor::Port.new; b = Ractor::Port.new; b << :b; a << :a; [Ractor.select(a, b)[1], Ractor.select(a, b)[1]] }
pr("monitor") { r = Ractor.new { Ractor.receive }; p = Ractor::Port.new; a = r.monitor(p); r << 1; m = p.receive; [a, m[0].equal?(r), m[1], r.monitor(p), p.receive[1]] }
pr("monitor aborted") { p = Ractor::Port.new; r = Ractor.new { Ractor.receive; raise "q" }; r.monitor(p); r << 1; p.receive[1] }
pr("monitor bad") { Ractor.current.monitor(1) }
pr("unmonitor ret") { r = Ractor.new { Ractor.receive }; p = Ractor::Port.new; r.monitor(p); a = r.unmonitor(p).equal?(r); r << 1; r.join; [a, p.receive(timeout: 0.02)] }
pr("monitor twice") { r = Ractor.new { Ractor.receive }; p = Ractor::Port.new; r.monitor(p); r.monitor(p); r << 1; r.join; [p.receive(timeout: 0.05)&.last, p.receive(timeout: 0.05)&.last] }
pr("count") { sleep 0.05; Ractor.count.class }
pr("ls get") { Ractor[:a] = 1; [Ractor[:a], Ractor["a"], Ractor.current[:a]] }
pr("ls other") { r = Ractor.new { Ractor.receive }; begin; r[:a]; ensure; r << 1; end }
pr("ls other set") { r = Ractor.new { Ractor.receive }; begin; r[:a] = 1; ensure; r << 1; end }
pr("ls bad key") { Ractor[1] }
pr("ls set ret") { Ractor.[]=(:b, 2) }
pr("store_if_absent") { [Ractor.store_if_absent(:q) { |x| [x, 1] }, Ractor.store_if_absent(:q) { 2 }] }
pr("store_if_absent nil") { Ractor.store_if_absent(:qn) { nil }; Ractor.store_if_absent(:qn) { 2 } }
pr("shareable consts") { [1, 2**70, 1.5, :a, nil, true, "a".freeze, "a".dup, [].freeze, [""].freeze, (1..2), Object, Mo, Ractor.current, Ractor::Port.new, Object.new.freeze, Object.new].map { |x| Ractor.shareable?(x) } }
pr("shareable proc?") { [proc {}, proc {}.freeze].map { |x| Ractor.shareable?(x) } }
pr("shareable range str") { [Ractor.shareable?("a".dup.."b".dup), Ractor.shareable?(Ractor.make_shareable("a".dup.."b".dup))] }
pr("shareable no arg") { Ractor.shareable? }
pr("make ret same") { a = ["x".dup]; b = Ractor.make_shareable(a); [a.equal?(b), a.frozen?, a[0].frozen?] }
pr("make copy") { a = ["x".dup]; b = Ractor.make_shareable(a, copy: true); [a.equal?(b), a.frozen?, b.frozen?, b[0].frozen?] }
pr("make proc self") { Ractor.make_shareable(proc {}) }
pr("make proc nil self") { pr0 = nil.instance_exec { proc { 5 } }; q = Ractor.make_shareable(pr0); [q.equal?(pr0), q.call, Ractor.shareable?(q)] }
pr("make hash default proc") { Ractor.make_shareable(Hash.new { 1 }) }
pr("make thread") { Ractor.make_shareable([$stdout.dup]) }
pr("make obj") { a = Pt.new("x".dup); Ractor.make_shareable(a); [a.frozen?, a.x.frozen?] }
pr("shareable_proc self") { [Ractor.shareable_proc { self }.call, Ractor.shareable_proc(self: 3) { self }.call] }
pr("shareable_proc bad self") { Ractor.shareable_proc(self: "x".dup) {} }
pr("shareable_proc no block") { Ractor.shareable_proc }
pr("shareable_proc kw") { Ractor.shareable_proc(foo: 1) {} }
pr("shareable_proc lambda?") { Ractor.shareable_proc { |a, b| [a, b] }.lambda? }
pr("shareable_proc of lambda") { Ractor.shareable_proc(&lambda { |a| a }).lambda? }
pr("shareable_proc args") { Ractor.shareable_proc { |a, b| [a, b] }.call(1) }
pr("shareable_lambda") { l = Ractor.shareable_lambda { |a| [self, a] }; [l.lambda?, l.call(1), (l.call rescue $!.class), Ractor.shareable?(l), l.frozen?] }
pr("shareable_lambda self") { Ractor.shareable_lambda(self: 3) { self }.call }
pr("shareable_lambda no block") { Ractor.shareable_lambda }
pr("shareable_proc unshareable var") { a = []; Ractor.shareable_proc { a } }
pr("shareable_proc reassigned") { a = 1; a = 2; Ractor.shareable_proc { a } }
pr("shareable_proc write") { a = 1; Ractor.shareable_proc { a = 2 } }
pr("isolate unshareable") { a = []; Ractor.new { a } }
pr("isolate two") { a = []; b = 1; Ractor.new { [b, a] } }
pr("isolate read") { a = 1; Ractor.new { a }.value }
pr("isolate reassigned") { a = 1; a = 2; Ractor.new { a }.value }
pr("isolate reassigned later") { a = 1; r = Ractor.new { a }; a = 2; r.value }
pr("isolate if-else") { a = nil; if $gv == 1 then a = 1 else a = 2 end; Ractor.new { a }.value }
pr("isolate ternary") { a = $gv == 1 ? 1 : 2; Ractor.new { a }.value }
pr("isolate or") { a = nil || 4; Ractor.new { a }.value }
pr("isolate case") { a = case $gv when 1 then :one else :two end; Ractor.new { a }.value }
pr("isolate op-assign") { a = 1; a += 1; Ractor.new { a }.value }
pr("isolate ||=") { a = nil; a ||= 1; Ractor.new { a }.value }
pr("isolate masgn") { a, b = 1, 2; Ractor.new { [a, b] }.value }
pr("isolate splat masgn") { a, *b = [1, 2].freeze; Ractor.new { a }.value }
pr("isolate block param") { [3].map { |i| Ractor.new { i }.value } }
pr("isolate block param written") { [3].map { |i| i = 4; Ractor.new { i }.value } }
pr("isolate in loop") { [1, 2].map { |i| t = i * 2; Ractor.new { t } }.map(&:value) }
pr("isolate while") { i = 0; rs = []; while i < 2; j = i; rs << Ractor.new { j }; i += 1; end; rs.map(&:value) }
pr("isolate nested write") { a = 1; [1].each { a = 2 }; Ractor.new { a }.value }
pr("isolate rescue var") { begin; raise "e"; rescue => e; end; Ractor.new { e }.value.class }
pr("isolate const str") { a = "s".freeze; Ractor.new { a }.value }
def m_opt(a = 5, k: 6) = Ractor.new { [a, k] }.value
pr("isolate opt args") { [m_opt, m_opt(1, k: 2)] }
def m_blk(&b) = Ractor.new { b }.value
pr("isolate block arg") { m_blk {} }
def m_rest(*r) = Ractor.new { r }.value
pr("isolate rest") { m_rest(1) }
def m_yield = Ractor.new { yield }
pr("isolate yield") { m_yield {} }
pr("isolate method") { Ractor.new(&1.method(:to_s)).value }
pr("isolate symbol") { Ractor.new(3, &:to_s).value }
pr("isolate lambda") { Ractor.new(3, &lambda { |x| x + 1 }).value }
pr("isolate lambda arity") { Ractor.new(&lambda { |x| x }).value }
pr("self in ractor") { Ractor.new { self.class }.value }
pr("gv read") { Ractor.new { $gv }.value }
pr("gv write") { Ractor.new { $gv = 2 }.value }
pr("gv rescue") { Ractor.new { begin; $gv; rescue => e; e.class; end }.value }
pr("const bad") { Ractor.new { BAD }.value }
pr("const set") { Ractor.new { Pt.const_set(:ZZ, 1) }.value }
pr("const missing") { Ractor.new { NoSuch }.value }
pr("cvar s") { Ractor.new { CV.s }.value }
pr("cvar u") { Ractor.new { CV.u }.value }
pr("cvar w") { Ractor.new { CV.w }.value }
pr("civar s") { Ractor.new { IV.s }.value }
pr("civar u reader") { Ractor.new { IV.u }.value }
pr("civar u direct") { Ractor.new { IV.uu }.value }
pr("civar w") { Ractor.new { IV.w }.value }
pr("civar writer") { Ractor.new { IV.u = 1 }.value }
pr("define_method") { Ractor.new { Pt.define_method(:zz) { 1 } }.value }
pr("class_eval def") { Ractor.new { Pt.class_eval { def zz = 1 }; Pt.new(1).respond_to?(:zz) }.value }
pr("builtin define") { Ractor.new { String.define_method(:zz) { 1 }; "".zz }.value }
pr("alias") { Ractor.new { Pt.alias_method(:yy, :x) }.value }
pr("include") { Ractor.new { Pt.include(Comparable) }.value }
pr("remove_method") { Ractor.new { Pt.remove_method(:x) }.value }
pr("extend") { Ractor.new { Pt.extend(Comparable) }.value }
pr("own class") { Ractor.new { c = Class.new { def hi = 1; @a = [1]; def self.a = @a }; [c.new.hi, c.a] }.value }
pr("own class sub") { Ractor.new { Class.new(Pt) { def y = x + 1 }.new(1).y }.value }
pr("toplevel def") { Ractor.new { def qq = 1; qq }.value }
pr("at_exit") { Ractor.new { at_exit {} }.value }
pr("copy arr") { a = [1, "x".dup]; b = Ractor.new(a) { |z| z }.value; [a == b, a.equal?(b)] }
pr("copy obj") { a = Pt.new([1]); b = Ractor.new(a) { |z| z.x << 2; z }.value; [a.x, b.x] }
pr("copy frozen str") { Ractor.new("x".freeze) { |z| z.frozen? }.value }
pr("copy proc") { Ractor.new(proc {}) { |z| z } }
pr("copy method") { Ractor.new(1.method(:to_s)) { |z| z } }
pr("copy io") { Ractor.new($stdout) { |z| z }.value.class }
pr("copy hash defproc") { Ractor.new(Hash.new { 1 }) { |z| z[1] }.value }
pr("copy singleton") { o = Object.new; def o.a = 1; Ractor.new(o) { |z| z.respond_to?(:a) }.value }
pr("copy anon class") { Ractor.new(Class.new { def a = 1 }.new) { |z| z.a }.value }
pr("copy anon struct") { Ractor.new(Struct.new(:a).new(4)) { |z| z.a }.value }
pr("anon class value") { c = Class.new; Ractor.new(c) { |z| z }.value.equal?(c) }
pr("move arr") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); [r.value, (a.size rescue show($!))] }
pr("move str") { a = "x" * 100; r = Ractor.new { Ractor.receive }; r.send(a, move: true); [r.value.size, (a.size rescue show($!))] }
pr("move frozen") { a = "x".freeze; r = Ractor.new { Ractor.receive }; r.send(a, move: true); [r.value, a] }
pr("move inspect") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); a.inspect }
pr("move ===") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); Ractor::MovedObject === a }
pr("move ==") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); a == 1 }
pr("move into concat") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); [].concat(a) }
pr("move into replace") { a = "x".dup; r = Ractor.new { Ractor.receive }; r.send(a, move: true); "".dup.replace(a) }
pr("move into +") { a = "x".dup; r = Ractor.new { Ractor.receive }; r.send(a, move: true); "" + a }
pr("move into interp") { a = "x".dup; r = Ractor.new { Ractor.receive }; r.send(a, move: true); "#{a}" }
pr("move into splat") { a = [1]; r = Ractor.new { Ractor.receive }; r.send(a, move: true); [*a].size }
pr("move proc") { r = Ractor.new { Ractor.receive }; begin; r.send(proc {}, move: true); ensure; r << 1; end }
pr("move twice") { a = [1]; r = Ractor.new { Ractor.receive; Ractor.receive }; r.send(a, move: true); begin; r.send(a, move: true); ensure; r << 1; end }
pr("unshareable value") { Ractor.new { a = [1]; a }.value }
pr("value proc") { Ractor.new { proc { 9 } }.value.call }
pr("value io") { Ractor.new { $stdout }.value.class }
pr("value lambda closure") { Ractor.new { z = 4; lambda { z } }.value.call }
pr("value own class obj") { Ractor.new { Class.new { def a = 3 }.new }.value.a }
pr("value singleton") { Ractor.new { o = Object.new; def o.a = 8; o }.value.a }
pr("object_id self") { r = Ractor.new { Ractor.current.object_id }; r.value == r.object_id }
pr("ractor frozen") { [Ractor.current.frozen?, Ractor::Port.new.frozen?] }
pr("hash key") { p = Ractor::Port.new; { p => 1 }[Ractor.new(p) { |z| z }.value] }
pr("exit") { Ractor.new { exit }.value }
pr("throw") { Ractor.new { throw :x }.value }
pr("return") { Ractor.new { next 5 }.value }
pr("break") { Ractor.new { break 5 }.value }
pr("deep raise") { Ractor.new { Ractor.new { raise "in" }.value }.value }
pr("stop iteration") { Ractor.new { loop { raise StopIteration }; 1 }.value }
pr("methods") { (Ractor.instance_methods(false) - [:inspect, :to_s]).select { |m| !m.to_s.start_with?("_") }.sort }
pr("smethods") { (Ractor.singleton_methods(false)).select { |m| !m.to_s.start_with?("_") }.sort }
pr("port methods") { (Ractor::Port.instance_methods(false)).select { |m| !m.to_s.start_with?("_") }.sort }
