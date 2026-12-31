# moved_probe.rb RECEIVER KIND FROM: what test/moved.rb runs. A moved object, by a reference in an instance variable, goes
# to every method of the receiver in several places of the arguments, from the FROM-th call on. For each it writes the
# number, so that one that crashes is known, and whether the method took it for an empty object of its kind.
require "ractor"
%w[json marshal base64 msgpack regexp].each { |name| begin; require name; rescue LoadError, StandardError; end }
WHAT, KIND, FROM = ARGV[0], ARGV[1], ARGV[2].to_i
SINK = Ractor.new { while Ractor.receive; end }
class Holder
  attr_accessor :it
end
Pair = Struct.new(:a, :b)
RECEIVERS = {
  "String" => -> { "abc".dup }, "Array" => -> { [3, 1] }, "Strings" => -> { ["b", "a"] }, "Hash" => -> { { "a" => 1 } },
  "Integer" => -> { 5 }, "Float" => -> { 1.5 }, "Symbol" => -> { :abc }, "Range" => -> { (1..3) }, "nil" => -> { nil },
  "Struct" => -> { Pair.new(1, 2) }, "Proc" => -> { proc { |*a| a.size } }, "Exception" => -> { StandardError.new("m") },
  "Class" => -> { Class.new }, "Object" => -> { Object.new }, "Time" => -> { Time.at(0) }, "Enumerator" => -> { [1, 2].each },
  "Regexp" => -> { Regexp.new("a") }, "Math" => -> { Math }, "File" => -> { File }, "Kernel" => -> { Kernel }, "JSON" => -> { JSON },
  "Marshal" => -> { Marshal }, "Base64" => -> { Base64 }, "MessagePack" => -> { MessagePack }, "String.class" => -> { String },
  "Array.class" => -> { Array }, "Hash.class" => -> { Hash }, "Integer.class" => -> { Integer }, "Process" => -> { Process },
  "IO" => -> { IO }, "Dir" => -> { Dir }, "Random" => -> { Random }, "GC" => -> { GC }
}
(puts RECEIVERS.keys; exit) if WHAT.nil?
# they wait, end the program, change files or processes, print, or run what they are given
LEFT_OUT = %i[
    __id__ __send__ abort at_exit binding chdir chroot class_eval class_exec class_variable_get clone create_from
    cycle daemon debugger define_method delete disable display downto dup enable eval exec exit exit! fork
    generational_mode= getc getch getpgid gets hash initialize initialize_copy instance_eval instance_exec
    interval_ratio= irb itself kill load loop memsize_of method_missing mkdir mkfifo module_eval module_exec
    new_from_fd object_id open p pid pipe popen popen3 pp print printf public_send putc putch puts raise read
    readline readlines remove_const rename require require_relative resume rmdir select send setsid setuid sleep
    sleep_ms sleep_us spawn srand start step step_ratio= stress= suspend_task sysopen system syswrite tap then
    throw times transfer trap truncate unlink upto usleep wait wait2 waitpid write yield
]
FULL = { "string" => -> { "abc".dup }, "long" => -> { "x" * 90 }, "array" => -> { [1, 2] }, "hash" => -> { { "a" => 1 } } }
EMPTY = { "string" => -> { "".dup }, "long" => -> { "".dup }, "array" => -> { [] }, "hash" => -> { {} } }
PLACES = { "x" => ->(o) { [o] }, "x, 1" => ->(o) { [o, 1] }, "1, x" => ->(o) { [1, o] }, "x, x" => ->(o) { [o, o] },
           "[x]" => ->(o) { [[o]] }, "[[1, x]]" => ->(o) { [[[1, o]]] }, "{ k: x }" => ->(o) { [{ k: o }] }, "'a', x" => ->(o) { ["a", o] } }

def outcome(receiver, name, args)
  value = receiver.__send__(name, *args)
  "= #{value.inspect[0, 60]} #{receiver.inspect[0, 60]}"
rescue Exception => e
  "! #{e.class}"
end

make = RECEIVERS[WHAT]
names = begin
  (make.call.methods - LEFT_OUT).reject { |m| m.to_s.start_with?("__") || m.to_s.end_with?("?=") }.sort_by(&:to_s)
rescue NameError # not in this build
  []
end
n = -1
names.each do |name|
  PLACES.each do |place, args|
    n += 1
    next if n < FROM

    STDOUT.write("@#{n}\n")
    STDOUT.flush
    holder = Holder.new
    holder.it = FULL[KIND].call
    SINK.send(holder.it, move: true)
    got = outcome(make.call, name, args.call(holder.it))
    next if got.start_with?("!")

    # it answers as for an empty one, and refuses an object of another kind: it did not see that this one is gone
    other = outcome(make.call, name, args.call(Object.new))
    next unless other.start_with?("!") && got == outcome(make.call, name, args.call(EMPTY[KIND].call))

    STDOUT.write("TAKEN #{WHAT}##{name}(#{place}), a moved #{KIND}: #{got}\n")
  end
end
SINK << nil
puts "end"
