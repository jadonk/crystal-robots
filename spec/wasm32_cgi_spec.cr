require "./spec_helper"
require "../src/crystal-robots"
require "../src/web/cgi"
require "json"

# The Fossil CGI built for wasm32 (`bin/crystal-robots-cgi.wasm`, from
# `src/cgi_wasm.cr`) must answer its error cases with its own pages. Crystal
# 1.18.2's `raise` on wasm32 prints the exception and traps instead of
# unwinding, so any error path that raises ends the instance with no usable
# response. `spec/support/wasm32_cgi_check.mjs` runs it as a WASI command,
# a fresh instance per request with only the CGI variables as environment.
{% if flag?(:crd_wasm32) %}
  private def wasm32_cgi(env : Hash(String, String), host : Array(String) = [] of String) : JSON::Any
    body = File.tempfile("crd-wasm32-cgi-body")
    begin
      output = IO::Memory.new
      args = ["spec/support/wasm32_cgi_check.mjs", "bin/crystal-robots-cgi.wasm", body.path] + host + env.map { |k, v| "#{k}=#{v}" }
      status = Process.run("node", args, output: output, error: Process::Redirect::Close)
      raise "CGI driver exited #{status.exit_code}" unless status.success?
      JSON.parse(output.to_s)
    ensure
      body.delete
    end
  end
{% end %}

private def cgi_env(path : String, caps : String, query = "", repository : String? = nil) : Hash(String, String)
  env = {
    "GATEWAY_INTERFACE"   => "CGI/1.1",
    "REQUEST_METHOD"      => "GET",
    "PATH_INFO"           => path,
    "QUERY_STRING"        => query,
    "SCRIPT_NAME"         => "/ext/robots",
    "FOSSIL_CAPABILITIES" => caps,
    "FOSSIL_USER"         => "jkridner",
  }
  env["FOSSIL_REPOSITORY"] = repository if repository
  env
end

describe "Fossil CGI (wasm32-unknown-wasi)" do
  wasm32_it "shows a robot that doesn't parse on its parse page, the same as native" do
    env = cgi_env("/parse", "oi", "src=#{URI.encode_www_form("puts {{{")}")
    report = wasm32_cgi(env)
    report["trapped"].as_bool.should be_false
    report["exit"].as_i.should eq 0
    page = report["stdout"].as_s
    page.should start_with "Status: 200 OK\r\n"
    page.should contain "**Parse error:** "
    native = IO::Memory.new
    CrystalRobots::Web::CGI.new(env, native, IO::Memory.new).serve
    page.should eq native.to_s
  end

  wasm32_it "reads saved robots through the host's query call, as native reads them with fossil" do
    text = "A saved robot, é.\n\n```crystal\n#{CrystalRobots::Web::EXAMPLES["target"]}\n```\n"
    artifact = "D 2026-12-20T00:00:00\nL robot/mine\nU jkridner\nW #{text.bytesize}\n#{text}\nZ 0123456789abcdef0123456789abcdef\n"
    rows = File.tempfile("crd-robots", ".json")
    begin
      rows.print([["robot/mine", artifact, artifact.bytesize]].to_json)
      rows.flush
      env = cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots")
      report = wasm32_cgi(env, ["--robots=#{rows.path}"])
      report["trapped"].as_bool.should be_false
      report["exit"].as_i.should eq 0
      report["queries"].as_i.should eq 1
      page = report["stdout"].as_s
      page.should start_with "Status: 200 OK\r\n"
      page.should contain "mine"
      native = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, native, IO::Memory.new)
      cgi.wiki = CrystalRobots::Web::WikiRobots.from_pages({"robot/mine" => text})
      cgi.serve
      page.should eq native.to_s
    ensure
      rows.delete
    end
  end

  wasm32_it "answers a malformed host reply with the read's 500 page, never a trap" do
    {
      "[]"                                                    => "isn't a JSON object",
      %({"error":42})                                         => "refused the saved-robot query: 42",
      %({"rows":[["robot/a","x"]]})                           => "a row of 2 cells, not 3",
      %({"rows":[["robot/a",{"base64":"eA=="},1]]})           => "not text",
      %({"rows":[["robot/a","x","big"]]})                     => "not a whole number",
      %({"rows":[["robot/a","D 1\\nW abc",9]]})               => "no text after it",
      %({"rows":[["robot/a","D 1\\nW\\nx",9]]})               => "has no size",
      %({"rows":[["robot/a","W -0\\nx\\n",9]]})               => "size -0 isn't a size",
      %({"rows":[["robot/a","W 1\\né\\n",9]]})                => "isn't valid UTF-8",
      %({"rows":[["robot/a","W 9999999999999999999\\nx",9]]}) => "isn't a size",
      %({"rows":[["robot/a","W 2147483647\\nx",9]]})          => "says 2147483647 bytes, but 1 follow",
      %({"rows":[["robot/a","W abc\\nhello",9]]})             => "size abc isn't a size",
      %({"rows":[["robot/a","W 99\\nabc",9]]})                => "says 99 bytes, but 3 follow",
    }.each do |reply, said|
      file = File.tempfile("crd-reply", ".json")
      begin
        file.print(reply)
        file.flush
        report = wasm32_cgi(cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots"), ["--query-reply=#{file.path}"])
        {reply, report["trapped"].as_bool}.should eq({reply, false})
        page = report["stdout"].as_s
        {reply, page.starts_with?("Status: 500 Internal Server Error\r\n")}.should eq({reply, true})
        {reply, page.includes?(said)}.should eq({reply, true})
      ensure
        file.delete
      end
    end
  end

  # Text that isn't JSON at all still traps, in JSON.parse: the host then
  # serves its error page (ollama docs/wasm-host.md, "Request and reply").
  wasm32_it "traps on a host reply that isn't JSON at all (the host's error page answers)" do
    file = File.tempfile("crd-reply", ".json")
    begin
      file.print("not json")
      file.flush
      wasm32_cgi(cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots"), ["--query-reply=#{file.path}"])["trapped"].as_bool.should be_true
    ensure
      file.delete
    end
  end

  wasm32_it "stays within 128 MiB reading saved robots past the reply budget, and says so" do
    # plain text, and pages of many small code fences, which cost the most
    # memory per byte to read (about nine times their size)
    ["x" * 120_000, "```\nx\n```\n" * 12_000].each do |big|
      rows = (0...300).map { |k| a = "D 1\nL robot/r#{k}\nW #{big.bytesize}\n#{big}\nZ 0\n"; ["robot/r#{k.to_s.rjust(3, '0')}", a, a.bytesize] }
      file = File.tempfile("crd-robots", ".json")
      begin
        file.print(rows.to_json)
        file.flush
        report = wasm32_cgi(cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots"), ["--robots=#{file.path}"])
        report["trapped"].as_bool.should be_false
        report["memory_bytes"].as_i64.should be < 128_i64 * 1024 * 1024
        report["stdout"].as_s.should contain("more than one request can hold")
      ensure
        file.delete
      end
    end
  end

  # The costliest success: fence-heavy robots just under the reply budget,
  # read and then listed (each source scanned for its code block).
  wasm32_it "lists fence-heavy saved robots just under the reply budget within 128 MiB" do
    big = "```\nx\n```\n" * 11_000
    rows = (0...55).map { |k| a = "D 1\nL robot/r#{k}\nW #{big.bytesize}\n#{big}\nZ 0\n"; ["robot/r#{k.to_s.rjust(3, '0')}", a, a.bytesize] }
    file = File.tempfile("crd-robots", ".json")
    begin
      file.print(rows.to_json)
      file.flush
      File.size(file.path).should be < CrystalRobots::Web::WikiRobots::HOST_BYTES_MAX
      File.size(file.path).should be > CrystalRobots::Web::WikiRobots::HOST_BYTES_MAX * 8 // 10
      report = wasm32_cgi(cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots"), ["--robots=#{file.path}"])
      report["trapped"].as_bool.should be_false
      report["stdout"].as_s.should start_with("Status: 200 OK\r\n")
      report["memory_bytes"].as_i64.should be < 128_i64 * 1024 * 1024
    ensure
      file.delete
    end
  end

  wasm32_it "shows the host's refusal of the query as the read's 500 page" do
    report = wasm32_cgi(cgi_env("/wiki-robots.json", "oij", repository: "crystal-robots"), ["--query-error=no such table: tag"])
    report["trapped"].as_bool.should be_false
    report["exit"].as_i.should eq 0
    report["stdout"].as_s.should eq "Status: 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\n500 Internal Server Error: saved robots: the host refused the saved-robot query: no such table: tag\n"
  end

  wasm32_it "answers a source that decodes to invalid UTF-8 with the 400 page" do
    report = wasm32_cgi(cgi_env("/parse", "oi", "src=%FF"))
    report["trapped"].as_bool.should be_false
    report["exit"].as_i.should eq 0
    report["stdout"].as_s.should eq "Status: 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n400 Bad Request: source is not valid UTF-8\n"
  end

  # Battles: on wasm32 the CGI runs matches with `Field#run_stepwise`
  # (no fibers); natively it keeps `Field#run`. The two give the same
  # match (spec/step_parity_spec.cr), so the pages must be identical.
  # Trunk's wasm32 build ends "FATAL: can't resume a running fiber".
  [{"a battle", "/battle", "r=counter&r=rabbit&limit=3000"},
   {"a series", "/battle", "r=counter&r=sniper&limit=3000&matches=3"},
   {"a tournament's first round", "/tournament", "r=counter&r=rabbit&r=sniper&seed=1&limit=3000"},
   {"a robot with top-level code", "/battle", "r=test&r=target&limit=3000"},
   {"a series ending at the top seed", "/battle", "r=counter&r=rabbit&matches=2&limit=15&seed=18446744073709551614"},
   {"a series past the top seed", "/battle", "r=counter&r=rabbit&matches=2&limit=15&seed=18446744073709551615"},
   {"a robot whose tan overflows", "/battle", "r=target&limit=3000&src=" + URI.encode_www_form("main(\"p\") do\n  puts tan(90)\nend\n")},
   {"a robot whose literal overflows Int32", "/battle", "r=target&limit=3000&src=" + URI.encode_www_form("main(\"p\") do\n  puts 2147483648\nend\n")}].each do |(what, path, query)|
    wasm32_it "runs #{what} without fibers, with the native page" do
      env = cgi_env(path, "oi", query)
      if what.includes?("tournament")
        first = IO::Memory.new
        CrystalRobots::Web::CGI.new(env, first, IO::Memory.new).serve
        start = first.to_s.match(/<a href="(.*?)"><button/).not_nil![1]
        env = cgi_env(path, "oi", HTML.unescape(start.split("?", 2)[1]))
      end
      report = wasm32_cgi(env)
      report["trapped"].as_bool.should be_false
      report["exit"].as_i.should eq 0
      native = IO::Memory.new
      CrystalRobots::Web::CGI.new(env, native, IO::Memory.new).serve
      native.to_s.should start_with "Status: 200 OK\r\n"
      report["stdout"].as_s.should eq native.to_s
    end
  end

  # Codex's third review of the battle slice: a pasted robot's decoded
  # source reached the parser unchecked and trapped.
  wasm32_it "answers a pasted robot that decodes to invalid UTF-8 with the 400 page" do
    report = wasm32_cgi(cgi_env("/battle", "oi", "r=target&src=%FF"))
    report["trapped"].as_bool.should be_false
    report["exit"].as_i.should eq 0
    report["stdout"].as_s.should eq "Status: 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n400 Bad Request: source is not valid UTF-8\n"
  end

  # The WASM host API caps a request at 128 MiB of linear memory, and
  # Crystal's allocator on wasm32 never frees. Before the step path stopped
  # allocating per cycle and parsing per fight, the first case ended at
  # 450 MiB and the second at 346 MiB.
  {"a six-robot tournament's first round"             => {"/tournament", "r=counter&r=rabbit&r=rook&r=sniper&r=target&r=test&seed=1&limit=30000&go=1"},
   "a four-robot battle that runs all 500,000 cycles" => {"/battle", "r=target&r=target&r=target&r=target&limit=500000"}}.each do |what, (path, query)|
    wasm32_it "fits #{what} in the host's 128 MiB, with the native page" do
      env = cgi_env(path, "oi", query)
      report = wasm32_cgi(env)
      report["trapped"].as_bool.should be_false
      report["exit"].as_i.should eq 0
      report["memory_bytes"].as_i64.should be < 128_i64 * 1024 * 1024
      native = IO::Memory.new
      CrystalRobots::Web::CGI.new(env, native, IO::Memory.new).serve
      native.to_s.should start_with "Status: 200 OK\r\n"
      report["stdout"].as_s.should eq native.to_s
    end
  end

  # Codex's second review of the memory slice: a robot printing a number
  # every cycle formatted each line before the 200-line cap dropped it.
  # Two copies (a lone pasted robot is cloned) for 500,000 cycles used
  # 8.88 MiB then and about 3.8 MiB now.
  wasm32_it "keeps numbers printed past the output cap from using memory" do
    printer = "main(\"p\") do\n  while true\n    puts 123456789\n  end\nend\n"
    env = cgi_env("/battle", "oi", "limit=500000&src=" + URI.encode_www_form(printer))
    report = wasm32_cgi(env)
    report["trapped"].as_bool.should be_false
    report["memory_bytes"].as_i64.should be < 6_i64 * 1024 * 1024
    native = IO::Memory.new
    CrystalRobots::Web::CGI.new(env, native, IO::Memory.new).serve
    report["stdout"].as_s.should eq native.to_s
  end
end
