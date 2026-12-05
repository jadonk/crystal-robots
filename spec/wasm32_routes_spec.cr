require "./spec_helper"
require "../src/crystal-robots"
require "../src/web/cgi"
require "json"

# Every route of the Fossil CGI, run as a WebAssembly app
# (bin/crystal-robots-cgi.wasm under node's WASI, a fresh instance per
# request, as the WASM host API runs one) with saved robots off, must give
# the same page as the native CGI in the same state, within the host's
# limits: 128 MiB of memory and 60 seconds per request. Each route prints a
# table row (status, time including the instance's start, peak memory) for
# the run's evidence.
private ROUTE_MEMORY_MAX = 128_i64 * 1024 * 1024
private ROUTE_TIME_MAX   = 60.0

private def route_env(path : String, query : String, caps : String, user : String) : Hash(String, String)
  {
    "GATEWAY_INTERFACE"   => "CGI/1.1",
    "REQUEST_METHOD"      => "GET",
    "PATH_INFO"           => path,
    "QUERY_STRING"        => query,
    "SCRIPT_NAME"         => "/ext/robots",
    "FOSSIL_CAPABILITIES" => caps,
    "FOSSIL_USER"         => user,
    "FOSSIL_REPOSITORY"   => "crystal-robots",
  }
end

# The native page with saved robots off, as the WebAssembly build has them.
private def native_page(env : Hash(String, String)) : String
  page = IO::Memory.new
  cgi = CrystalRobots::Web::CGI.new(env, page, IO::Memory.new)
  cgi.wiki = CrystalRobots::Web::WikiRobots.switched_off
  cgi.serve
  page.to_s
end

# The links a tournament page offers to its next stage, until the champion.
private def tournament_stages(start_query : String) : Array(String)
  stages = [start_query]
  page = native_page(route_env("/tournament", start_query, "oi", "u"))
  link = page.match(/<a href="[^"?]*\?([^"]*)"><button/).try { |m| HTML.unescape(m[1]) }
  while link && stages.size < 12
    stages << link
    page = native_page(route_env("/tournament", link, "oi", "u"))
    link = page.match(/\[Run next round[^\]]*\]\([^)?]*\?([^)]*)\)/).try { |m| m[1] }
  end
  stages
end

private ROUTES = [
  {"overview", "", "", "oij", "u"},
  {"overview, signed out", "", "", "oh", "nobody"},
  {"version", "version", "", "oi", "u"},
  {"docs", "docs", "", "oi", "u"},
  {"docs page", "docs/index.html", "", "oi", "u"},
  {"example page", "examples/sniper", "", "oi", "u"},
  {"unknown page", "nowhere", "", "oi", "u"},
  {"parse form", "parse", "", "oi", "u"},
  {"parse a robot", "parse", "src=" + URI.encode_www_form(CrystalRobots::Web::EXAMPLES["counter"]), "oi", "u"},
  {"parse, signed out", "parse", "", "oh", "nobody"},
  {"battle form", "battle", "", "oij", "u"},
  {"battle", "battle", "r=counter&r=rabbit", "oij", "u"},
  {"battle, four robots, longest", "battle", "r=counter&r=rabbit&r=rook&r=sniper&limit=500000", "oij", "u"},
  {"battle, four robots, all 500,000 cycles", "battle", "r=target&r=target&r=target&r=target&limit=500000", "oij", "u"},
  {"series, ten matches", "battle", "r=sniper&r=rook&limit=60000&matches=10", "oij", "u"},
  {"battle asking for a saved robot", "battle", "r=counter&w=mine", "oij", "u"},
  {"tournament form", "tournament", "", "oij", "u"},
  {"tournament asking for a saved robot", "tournament", "r=counter&r=rabbit&w=mine", "oij", "u"},
  {"saved robot page", "wiki/mine", "", "oij", "u"},
  {"saved robots list", "wiki-robots.json", "", "oij", "u"},
]

describe "Fossil CGI routes (wasm32-unknown-wasi, saved robots off)" do
  routes = ROUTES.map { |(what, path, query, caps, user)| {what, "/" + path, query, caps, user} }
  {% if flag?(:crd_wasm32) %}
    all = %w[counter rabbit rook sniper target test].map { |n| "r=#{n}" }.join("&")
    stages = tournament_stages("#{all}&seed=1&limit=30000")
    # the last stage must be the champion's page, or the ladder was cut short
    raise "tournament did not reach its champion" unless native_page(route_env("/tournament", stages.last, "oi", "u")).includes?("hampion")
    stages.each_with_index do |query, k|
      routes << {"tournament, stage #{k}", "/tournament", query, "oi", "u"}
    end
  {% end %}

  wasm32_it "serves every route as native does, within 128 MiB and 60 s" do
    {% if flag?(:crd_wasm32) %}
      puts "\n| Route | Status | Same as native | Time | Peak memory |\n| --- | --- | --- | --- | --- |"
      routes.each do |(what, path, query, caps, user)|
        env = route_env(path, query, caps, user)
        body = File.tempfile("crd-route")
        args = ["spec/support/wasm32_cgi_check.mjs", "bin/crystal-robots-cgi.wasm", body.path] + env.map { |k, v| "#{k}=#{v}" }
        output = IO::Memory.new
        started = Time.instant
        status = Process.run("node", args, output: output, error: Process::Redirect::Close)
        seconds = (Time.instant - started).total_seconds
        body.delete
        status.success?.should be_true
        report = JSON.parse(output.to_s)
        page = report["stdout"].as_s
        native = native_page(env)
        same = page == native
        memory = report["memory_bytes"].as_i64
        puts "| #{what} | #{page[/\AStatus: ([^\r]*)/, 1]? || "?"} | #{same ? "yes" : "NO"} | #{(seconds * 1000).round.to_i} ms | #{(memory / 1048576.0).round(1)} MiB |"
        {what, report["trapped"].as_bool}.should eq({what, false})
        {what, same}.should eq({what, true})
        # pages that would list saved robots say they are off, and why
        if {"overview", "battle form", "tournament form"}.includes?(what)
          {what, page.includes?("Saved robots are off: ")}.should eq({what, true})
        end
        {what, memory < ROUTE_MEMORY_MAX}.should eq({what, true})
        {what, seconds < ROUTE_TIME_MAX}.should eq({what, true})
      end
    {% end %}
  end
end
