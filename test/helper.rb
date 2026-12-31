# What run.rb and each.rb put in front of the tests.
class Picotest::Test
  alias __finish_test finish_test

  # A test that ends without a check judged nothing, so it fails. Where it can not run, it says why: skip "why".
  def finish_test
    __finish_test
    judged = @result["success_count"] + %w[failures exceptions skipped].sum { |kind| @result[kind].size }
    if judged == @judged.to_i
      report_exception({ method: @current_test, raise_message: "ended without a check, and did not say why with skip" })
      judged += 1
    end
    @judged = judged
    @result["tests"] = @result["tests"].to_i + 1
  end

  # A port for a server: another one each time, and in each process that runs tests meanwhile. They are below those that
  # Linux gives to connections (32768 and up).
  def free_port
    @ports = @ports.to_i + 1
    20_000 + Process.pid % 600 * 20 + @ports % 20
  end

  # For a test that has a command send SIGINT to this process
  def needs_sigint
    popen = Object.const_defined?(:IO) && IO.respond_to?(:popen)
    skip "SIGINT: no command can be started here to send it" unless popen
    begin
      IO.popen("true").read
    rescue IOError # wasm has the method all the same
      skip "SIGINT: no command can be started here to send it"
    end
    old = Signal.trap(:INT) { }
    caught = Machine.__trap_sigint(true)
    Signal.trap(:INT, old || "DEFAULT")
    skip "SIGINT: this process ignores it, as one that a shell started in the background does" unless caught
  end
end
