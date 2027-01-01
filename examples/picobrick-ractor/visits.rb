# One number that all connections change.
#   picoruby visits.rb [PORT]
#
# With `visits = 0` and `visits += 1` the server would stay with Tasks, and say so: a Ractor can not share a variable that
# is written again. A Ractor::TVar is made for that, and picobrick without the gem runs the same program.
require "picobrick"
require "ractor-sharing"

visits = Ractor::TVar.new(0)
app = lambda do |_request|
  count = Ractor.atomically { visits.value += 1 }
  [200, { "content-type" => "text/plain" }, "visitor #{count}\n"]
end

server = Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server
server.new(app: app, port: (ARGV[0] || 8080).to_i).start
