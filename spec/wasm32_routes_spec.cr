require "./spec_helper"
require "../src/crystal-robots"
require "../src/web/cgi"
require "json"

# Every route of the Fossil CGI, run as a WebAssembly app
# (bin/crystal-robots-cgi.wasm under node's WASI, a fresh instance per
# request, as the WASM host API runs one) with one saved robot, "mine",
# served by the harness's stand-in console_host query, must give the same
# page as the native CGI reading the same robot, within the host's
# limits: 128 MiB of memory and 60 seconds per request. Each route prints a
# table row (status, time including the instance's start, peak memory) for
# the run's evidence.
private ROUTE_MEMORY_MAX = 128_i64 * 1024 * 1024
private ROUTE_TIME_MAX   = 60.0

# A request: what it is, path, query, capabilities, user, and a POST body
# (nil for a GET).
private alias Route = {String, String, String, String, String, String?}

private def route_env(path : String, query : String, caps : String, user : String, body : String?) : Hash(String, String)
  env = {
    "GATEWAY_INTERFACE"   => "CGI/1.1",
    "REQUEST_METHOD"      => body ? "POST" : "GET",
    "PATH_INFO"           => path,
    "QUERY_STRING"        => query,
    "SCRIPT_NAME"         => "/ext/robots",
    "FOSSIL_CAPABILITIES" => caps,
    "FOSSIL_USER"         => user,
    "FOSSIL_REPOSITORY"   => "crystal-robots",
  }
  if body
    env["CONTENT_LENGTH"] = body.bytesize.to_s
    env["CONTENT_TYPE"] = "application/x-www-form-urlencoded"
  end
  env
end

# The saved robot both sides see: a wiki page's text, and the artifact the
# stand-in host serves for it (the W card's byte count, then the text).
private SAVED_TEXT     = "A saved robot, é.\n\n```crystal\n#{CrystalRobots::Web::EXAMPLES["target"]}\n```\n"
private SAVED_ARTIFACT = "D 2026-12-20T00:00:00\nL robot/mine\nU u\nW #{SAVED_TEXT.bytesize}\n#{SAVED_TEXT}\nZ 0123456789abcdef0123456789abcdef\n"

# The native page reading that saved robot.
private def native_page(env : Hash(String, String), body : String? = nil) : String
  page = IO::Memory.new
  cgi = CrystalRobots::Web::CGI.new(env, page, IO::Memory.new(body || ""))
  cgi.wiki = CrystalRobots::Web::WikiRobots.from_pages({"robot/mine" => SAVED_TEXT})
  cgi.serve
  page.to_s
end

private def tournament_page(query : String) : String
  native_page(route_env("/tournament", query, "oi", "u", nil))
end

# The queries of a tournament's stages, from its form to the champion.
private def tournament_stages(start_query : String) : Array(String)
  stages = [start_query]
  link = tournament_page(start_query).match(/<a href="[^"?]*\?([^"]*)"><button/).try { |m| HTML.unescape(m[1]) }
  while link && stages.size < 12
    stages << link
    link = tournament_page(link).match(/\[Run next round[^\]]*\]\([^)?]*\?([^)]*)\)/).try { |m| m[1] }
  end
  stages
end

# A POST body of exactly BODY_LIMIT bytes whose source is exactly
# SOURCE_LIMIT characters: a robot after a comment of characters chosen by
# their encoded size (a 1, % 3, é 6, € 9 bytes).
private def limit_body : String
  robot = CrystalRobots::Web::EXAMPLES["target"]
  chars = CrystalRobots::Web::CGI::SOURCE_LIMIT - 2 - robot.size # "#" and "\n"
  bytes = CrystalRobots::Web::CGI::BODY_LIMIT - "source=".bytesize - URI.encode_www_form("#\n" + robot).bytesize
  extra = bytes - chars # each character costs 1 byte, plus 2, 5 or 8 more
  e = extra % 2 == 1 ? 1 : 0
  euro = (extra - 5 * e) // 8
  pct = (extra - 5 * e - 8 * euro) // 2
  comment = "€" * euro + "é" * e + "%" * pct + "a" * (chars - euro - e - pct)
  body = "source=" + URI.encode_www_form("#" + comment + "\n" + robot)
  raise "limit body is #{body.bytesize} bytes" unless body.bytesize == CrystalRobots::Web::CGI::BODY_LIMIT
  body
end

private ROUTES = [
  {"overview", "", "", "oij", "u", nil},
  {"overview, signed out", "", "", "oh", "nobody", nil},
  {"version", "version", "", "oi", "u", nil},
  {"docs", "docs", "", "oi", "u", nil},
  {"docs page", "docs/index.html", "", "oi", "u", nil},
  {"example page", "examples/sniper", "", "oi", "u", nil},
  {"unknown page", "nowhere", "", "oi", "u", nil},
  {"parse form", "parse", "", "oi", "u", nil},
  {"parse a robot", "parse", "src=" + URI.encode_www_form(CrystalRobots::Web::EXAMPLES["counter"]), "oi", "u", nil},
  {"parse, POST (redirects)", "parse", "", "oi", "u", "source=" + URI.encode_www_form(CrystalRobots::Web::EXAMPLES["target"])},
  {"parse, POST past the paste limit (rendered)", "parse", "", "oi", "u", "source=" + URI.encode_www_form("# padding\n" * 700 + CrystalRobots::Web::EXAMPLES["counter"])},
  {"parse, POST at the source and body limits", "parse", "", "oi", "u", limit_body},
  {"parse, signed out", "parse", "", "oh", "nobody", nil},
  {"battle form", "battle", "", "oij", "u", nil},
  {"battle", "battle", "r=counter&r=rabbit", "oij", "u", nil},
  {"battle, four robots, longest", "battle", "r=counter&r=rabbit&r=rook&r=sniper&limit=500000", "oij", "u", nil},
  {"battle, four robots, all 500,000 cycles", "battle", "r=target&r=target&r=target&r=target&limit=500000", "oij", "u", nil},
  {"series, ten matches", "battle", "r=sniper&r=rook&limit=60000&matches=10", "oij", "u", nil},
  {"series, all 600,000 cycles", "battle", "r=target&r=target&r=target&r=target&limit=60000&matches=10", "oij", "u", nil},
  {"battle asking for a saved robot", "battle", "r=counter&w=mine", "oij", "u", nil},
  {"tournament form", "tournament", "", "oij", "u", nil},
  {"tournament asking for a saved robot", "tournament", "r=counter&r=rabbit&w=mine", "oij", "u", nil},
  {"saved robot page", "wiki/mine", "", "oij", "u", nil},
  {"saved robots list", "wiki-robots.json", "", "oij", "u", nil},
] of Route

describe "Fossil CGI routes (wasm32-unknown-wasi, one saved robot through the host)" do
  routes = ROUTES.map { |(what, path, query, caps, user, body)| {what, "/" + path, query, caps, user, body} }
  {% if flag?(:crd_wasm32) %}
    names = %w[counter rabbit rook sniper target test]
    stages = tournament_stages(names.map { |n| "r=#{n}" }.join("&") + "&seed=1&limit=30000")
    # the last stage must be the champion's page, or the ladder was cut short
    raise "tournament did not reach its champion" unless tournament_page(stages.last).includes?("wins the Tournament!")
    stages.each_with_index { |query, k| routes << {"tournament, stage #{k}", "/tournament", query, "oi", "u", nil} }
    # the most work one request may do: 32 entrants' pools at the cycle
    # budget (pairs times limit within SERIES_CYCLE_MAX)
    pairs = CrystalRobots::Tournament.pool_sizes(32).sum { |n| n * (n - 1) // 2 }
    limit = (CrystalRobots::Web::CGI::SERIES_CYCLE_MAX // pairs).to_i32
    biggest = tournament_stages((0...32).map { |k| "r=#{names[k % names.size]}" }.join("&") + "&seed=1&limit=#{limit}")
    raise "32-entrant tournament did not start" unless biggest.size > 1
    routes << {"tournament, 32 entrants, pools at the cycle budget (limit #{limit})", "/tournament", biggest[1], "oi", "u", nil}
    # 32 robots that never fight back: every pool fight a draw, so the most
    # retries and tie-breaks the pools can take at that limit
    targets = tournament_stages((0...32).map { "r=target" }.join("&") + "&seed=1&limit=#{limit}")
    raise "32-target tournament did not start" unless targets.size > 1
    routes << {"tournament, 32 targets, pools at the cycle budget (limit #{limit})", "/tournament", targets[1], "oi", "u", nil}
  {% end %}

  wasm32_it "serves every route as native does, within 128 MiB and 60 s" do
    {% if flag?(:crd_wasm32) %}
      puts "\n| Route | Status | Same as native | Time | Peak memory |\n| --- | --- | --- | --- | --- |"
      robots_file = File.tempfile("crd-robots", ".json")
      robots_file.print([["robot/mine".to_slice.hexstring.upcase, SAVED_ARTIFACT.to_slice.hexstring.upcase, SAVED_ARTIFACT.bytesize]].to_json)
      robots_file.flush
      routes.each do |(what, path, query, caps, user, body)|
        env = route_env(path, query, caps, user, body)
        body_file = File.tempfile("crd-route")
        body_file.print(body || "")
        body_file.flush
        # a guest that hangs is cut off past the limit instead of stalling the run
        args = ["70", "node", "spec/support/wasm32_cgi_check.mjs", "bin/crystal-robots-cgi.wasm", body_file.path, "--robots=#{robots_file.path}"] + env.map { |k, v| "#{k}=#{v}" }
        output = IO::Memory.new
        # Time.monotonic, not Time.instant: the Pages workflow runs Crystal 1.18.2,
        # which has no Time.instant (it came in 1.19, as x86-1's host runs)
        started = Time.monotonic
        status = Process.run("timeout", args, output: output, error: Process::Redirect::Close)
        seconds = (Time.monotonic - started).total_seconds
        body_file.delete
        {what, status.success?}.should eq({what, true})
        report = JSON.parse(output.to_s)
        page = report["stdout"].as_s
        native = native_page(env, body)
        same = page == native
        memory = report["memory_bytes"].as_i64
        puts "| #{what} | #{page[/\AStatus: ([^\r]*)/, 1]? || "?"} | #{same ? "yes" : "NO"} | #{(seconds * 1000).round.to_i} ms | #{(memory / 1048576.0).round(1)} MiB |"
        {what, report["trapped"].as_bool}.should eq({what, false})
        {what, report["exit"].as_i?}.should eq({what, 0})
        {what, same}.should eq({what, true})
        {what, memory < ROUTE_MEMORY_MAX}.should eq({what, true})
        {what, seconds < ROUTE_TIME_MAX}.should eq({what, true})
        # pages that list saved robots list "mine", read through the host
        if {"overview", "battle form", "tournament form", "saved robots list"}.includes?(what)
          {what, page.includes?("mine")}.should eq({what, true})
        end
        # pool stages finished their fights, not a budget refusal
        if what.includes?("pools at the cycle budget")
          {what, page.includes?("The pools are done.")}.should eq({what, true})
        end
        if what == "parse, POST (redirects)"
          {what, page.starts_with?("Status: 302 Found\r\nLocation: /ext/robots/parse?src=")}.should eq({what, true})
        end
        if what == "parse, POST at the source and body limits"
          source = HTTP::Params.parse(body.not_nil!)["source"]
          {what, body.not_nil!.bytesize, source.size}.should eq({what, CrystalRobots::Web::CGI::BODY_LIMIT, CrystalRobots::Web::CGI::SOURCE_LIMIT})
          {what, page.starts_with?("Status: 200 OK\r\n") && page.includes?("Checks passed")}.should eq({what, true})
        end
        # the saved robot's own page and a battle with it are served, not refused
        if {"saved robot page", "battle asking for a saved robot"}.includes?(what)
          {what, page.starts_with?("Status: 200 OK\r\n")}.should eq({what, true})
        end
      end
      robots_file.delete
    {% end %}
  end
end
