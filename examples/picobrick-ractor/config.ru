# A Rack app, for the picobrick command: picobrick [-p PORT] config.ru
run ->(env) { [200, { "content-type" => "text/plain" }, ["hello #{env["PATH_INFO"]}\n"]] }
