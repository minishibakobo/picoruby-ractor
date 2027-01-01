# A Web server as one writes it for picobrick. Only the class of the server, in the last lines, is about Ractors.
#   picoruby app.rb [PORT]
#
#   /          answers at once
#   /report    a list of 20 people as JSON
#   /primes    counts the prime numbers below 100,000, which takes about half a second
require "picobrick"
require "json"

def primes(limit) = (2...limit).count { |n| (2..Math.sqrt(n).to_i).none? { |d| n % d == 0 } }

def people = (1..20).map { |i| { "id" => i, "name" => "user #{i}", "email" => "user#{i}@example.com", "score" => i * 1.25 } }

app = lambda do |request|
  case request.path
  when "/"       then [200, { "content-type" => "text/plain" }, "hello\n"]
  when "/report" then [200, { "content-type" => "application/json" }, JSON.generate(people)]
  when "/primes" then [200, { "content-type" => "text/plain" }, "#{primes(100_000)}\n"]
  else                [404, { "content-type" => "text/plain" }, "not found\n"]
  end
end

# In a build without this gem it is Picobrick::Server, to compare the two
server = Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Server : Picobrick::Server
server.new(app: app, port: (ARGV[0] || 8080).to_i).start
