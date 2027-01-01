# A Rack app.
#   picoruby rack.rb [PORT]
require "picobrick"

app = ->(env) { [200, { "content-type" => "text/plain" }, ["hello #{env["PATH_INFO"]}\n"]] }

# In a build without this gem it is Rackup::Handler::Picobrick, to compare the two
handler = Object.const_defined?(:PicobrickRactor) ? PicobrickRactor::Handler : Rackup::Handler::Picobrick
handler.run(app, Port: (ARGV[0] || 8080).to_i)
