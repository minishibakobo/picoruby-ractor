# One Ractor owns a thing that must not be used by two at once (a bus, a display, a file);
# the others send it their requests. On a board the owner is the only one that touches the device.
require 'ractor'

owner = Ractor.new do
  log = []
  loop do
    reply, from, value = Ractor.receive
    break log if reply.nil?

    log << "#{from}=#{value}"
    reply << log.size
  end
end

users = %w[a b c].map do |name|
  Ractor.new(name, owner) do |me, bus|
    port = Ractor::Port.new
    3.times { |i| bus << [port, me, i]; port.receive }
  end
end
users.each(&:join)
owner << [nil, nil, nil]
p owner.value.sort                          # => ["a=0", "a=1", "a=2", "b=0", ... "c=2"]
