require "./spec_helper"
require "../src/web/cgi"
require "json"
require "uri"

private def run_cgi(caps : String, path : String, method = "GET", query = "", body = "", script = "/ext/robots", user = "jkridner") : String
  env = {
    "GATEWAY_INTERFACE"   => "CGI/1.1",
    "REQUEST_METHOD"      => method,
    "PATH_INFO"           => path,
    "QUERY_STRING"        => query,
    "SCRIPT_NAME"         => script,
    "FOSSIL_CAPABILITIES" => caps,
    "FOSSIL_USER"         => user,
    "CONTENT_LENGTH"      => body.bytesize.to_s,
  }
  reply = IO::Memory.new
  CrystalRobots::Web::CGI.new(env, reply, IO::Memory.new(body)).serve
  reply.to_s
end

private def run_tournament(caps : String, query : String, wiki : CrystalRobots::Web::WikiRobots? = nil, user = "jkridner", script = "/ext/robots") : String
  env = {
    "GATEWAY_INTERFACE" => "CGI/1.1", "REQUEST_METHOD" => "GET", "PATH_INFO" => "/tournament",
    "QUERY_STRING" => query, "SCRIPT_NAME" => script, "FOSSIL_CAPABILITIES" => caps, "FOSSIL_USER" => user,
  }
  reply = IO::Memory.new
  cgi = CrystalRobots::Web::CGI.new(env, reply)
  cgi.wiki = wiki if wiki
  cgi.serve
  reply.to_s
end

private def follow_parse_redirect(reply : String, caps : String, user = "jkridner") : String
  reply.should start_with "Status: 302 Found\r\n"
  location = reply.match(/Location: (.*?)\r\n/).not_nil![1]
  query = location.split("?", 2)[1]? || ""
  run_cgi(caps, "/parse", "GET", query, user: user)
end

private def run_next_round(reply : String, caps : String, wiki : CrystalRobots::Web::WikiRobots?, script = "/ext/robots") : String
  link = reply.lines.find { |l| l.includes?("Run next round") }.not_nil!
  url = link.match(/\]\((.*?)\)/).not_nil![1]
  query = url.split("?", 2)[1]
  run_tournament(caps, query, wiki, script: script)
end

private def run_start_round1(reply : String, caps : String, wiki : CrystalRobots::Web::WikiRobots?, script = "/ext/robots") : String
  url = reply.match(/<a href="(.*?)"><button/).not_nil![1]
  query = url.split("?", 2)[1]
  run_tournament(caps, query, wiki, script: script)
end

SAVED_ROBOTS = {
  "robot/spinner" => "```crystal\nmain(\"Spinner\") do\n  while true\n    drive(90, 30)\n  end\nend\n```\n",
  "robot/zigzag"  => "```crystal\nmain(\"Zigzag\") do\n  while true\n    drive(45, 40)\n    sleep\n    drive(135, 40)\n    sleep\n  end\nend\n```\n",
}

describe CrystalRobots::Web::CGI do
  it "refuses anonymous users without read capability" do
    reply = run_cgi("", "/")
    reply.should start_with "Status: 403"
    reply.should_not contain "Content-Type: text/x-markdown"
  end

  it "serves the overview as Markdown under the Fossil chrome" do
    reply = run_cgi("oh", "/")
    reply.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown\r\n\r\n# Crystal Robots"
    reply.should contain "[counter.cr](/ext/robots/examples/counter)"
    reply.should contain "logged in as `jkridner`"
    reply.should contain "[Build your own robot](#{CrystalRobots::Web::CGI::EDITOR_URL})"
  end

  it "names only example robots for the tournament when the viewer cannot read saved ones" do
    reply = run_cgi("oi", "/")
    reply.should contain "every example robot can enter"
    reply.should_not contain "every saved robot and example can enter"
  end

  it "names saved robots for the tournament only for a wiki reader while they are on" do
    on = CrystalRobots::Web::WikiRobots.from_pages({"robot/spinner" => "```crystal\nmain(\"Spinner\") do\nend\n```\n"})
    saved, examples = "every saved robot and example can enter", "every example robot can enter"
    {on => {saved, examples}, CrystalRobots::Web::WikiRobots.switched_off => {examples, saved}}.each do |wiki, (want, other)|
      env = {"PATH_INFO" => "/", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner"}
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = wiki
      cgi.serve
      reply.to_s.should contain want
      reply.to_s.should_not contain other
    end
  end

  it "accepts admin and setup alone, and a login's effective capabilities as Fossil gives them" do
    ["a", "s", "ou", "eoihv"].each do |caps|
      run_cgi(caps, "/version").should contain "crystal-robots #{CrystalRobots::VERSION}"
    end
  end

  # FOSSIL_CAPABILITIES is already the effective set: a literal u (Reader) or
  # v (Developer) grants nothing beyond the letters listed with it.
  it "grants nothing for a literal u or v beyond the letters Fossil listed" do
    # Fossil sends a bare u or v when the reader or developer user has no
    # capabilities: that login has no o, h or j, so the app's own gate refuses it.
    ["u", "v"].each do |caps|
      reply = run_cgi(caps, "/version")
      {caps, reply.starts_with?("Status: 403 Forbidden")}.should eq({caps, true})
      {caps, reply.includes?("crystal-robots #{CrystalRobots::VERSION}")}.should eq({caps, false})
      {caps, run_cgi(caps, "/").starts_with?("Status: 403 Forbidden")}.should eq({caps, true})
      {caps, run_cgi(caps, "/wiki-robots.json").starts_with?("Status: 200")}.should eq({caps, false})
    end
    on = CrystalRobots::Web::WikiRobots.from_pages({"robot/spinner" => "```crystal\nmain(\"Spinner\") do\nend\n```\n"})
    {"ou" => false, "eoihv" => false, "ouj" => true, "eoihjv" => true}.each do |caps, shown|
      env = {"PATH_INFO" => "/", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => caps, "FOSSIL_USER" => "u"}
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = on
      cgi.serve
      {caps, reply.to_s.includes?("spinner")}.should eq({caps, shown})
      {caps, cgi.wiki_visible?}.should eq({caps, shown})
    end
  end
  it "shows an example with its derivation" do
    reply = run_cgi("o", "/examples/counter")
    reply.should contain "# counter\n"
    reply.should contain "main(\"Counter\") do"
    reply.should contain "## Derivation"
    reply.should contain "  0 lex "
    reply.should contain "Checks passed"
  end

  it "returns 404 for an unknown example" do
    run_cgi("o", "/examples/nope").should start_with "Status: 404"
  end

  it "parses posted source and shows errors with a location" do
    ok = follow_parse_redirect(run_cgi("oi", "/parse", "POST", "", "source=puts+1%2B2"), "oi")
    ok.should contain "  1 add "
    bad = follow_parse_redirect(run_cgi("oi", "/parse", "POST", "", "source=if+x%0Aputs+1"), "oi")
    bad.should contain "**Parse error:** Cannot reduce"
    bad.should contain "at 1:1"
  end

  it "keeps the submitted source in the editor so a refresh or Back never loses it" do
    reply = run_cgi("oi", "/parse", "GET", "src=" + URI.encode_www_form("puts 1+2"))
    reply.should contain "<textarea name=\"source\" rows=\"12\" cols=\"70\">puts 1+2</textarea>"
    # a source too long to fit in a link's URL guard is rendered straight
    # from the POST body instead of redirecting, but the editor still holds it
    huge_source = "puts 1\n" * 4_000
    page = run_cgi("oi", "/parse", "POST", "", "source=" + URI.encode_www_form(huge_source))
    page.should start_with "Status: 200 OK"
    page.should contain "<textarea name=\"source\" rows=\"12\" cols=\"70\">#{HTML.escape(huge_source)}</textarea>"
  end

  it "makes a parse result reproducible from its URL, like a battle" do
    posted = run_cgi("oi", "/parse", "POST", "", "source=" + URI.encode_www_form("puts 1+2"))
    posted.should start_with "Status: 302 Found\r\n"
    location = posted.match(/Location: (.*?)\r\n/).not_nil![1]
    location.should contain "/parse?src="
    query = location.split("?", 2)[1]
    first = run_cgi("oi", "/parse", "GET", query)
    second = run_cgi("oi", "/parse", "GET", query)
    first.should eq second
    first.should contain "  1 add "
    first.should contain "<textarea name=\"source\""
  end

  it "shows the battle form and runs a seeded match with a Pikchr frame" do
    form = run_cgi("oi", "/battle")
    form.should contain "name=\"r\" value=\"counter\""
    form.should contain "action=\"/ext/robots/battle\""
    page = run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000")
    page.should contain "# Battle: counter vs target"
    page.should contain "```pikchr"
    page.should contain "R1: circle"
    page.should contain "| counter |"
    page.should contain "[Pick again](/ext/robots/battle)"
    again = run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000")
    again.should eq page
    first = run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000&frame=0")
    first.should contain "## Frame 1 of"
    moved = run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=40000")
    moved.should contain "line thin color" # trails, once a robot has moved
    # animation first, static frame second, result last
    page.index("<svg ").not_nil!.should be < page.index("```pikchr").not_nil!
    page.index("```pikchr").not_nil!.should be < page.index("## Result").not_nil!
    page.should contain "<animateTransform attributeName=\"transform\" type=\"translate\""
    page.should contain "type=\"rotate\""
    page.should contain "repeatCount=\"indefinite\""
    page.should contain "| cannon |"
  end

  it "lets a pasted robot fight and reports its problems" do
    src = URI.encode_www_form("main(\"Me\") do\n  while true\n    drive(90, 50)\n  end\nend\n")
    page = run_cgi("oi", "/battle", "GET", "r=target&src=#{src}&seed=1&limit=1500")
    page.should contain "# Battle: yours vs target"
    page.should contain "src=main"
    broken = run_cgi("oi", "/battle", "GET", "src=#{URI.encode_www_form("puts nope\n")}&limit=300")
    broken.should contain "| yours | failed |"
    broken.should contain "undefined variable or function nope at 1:6"
    checked = follow_parse_redirect(run_cgi("oi", "/parse", "POST", "", "source=puts+nope"), "oi")
    checked.should contain "**Problems:**"
  end

  it "cannot be broken out of a code fence, a table or the editor's textarea by user text" do
    raw = "puts 1\n```\n# injected heading\n<script>x</script>\n"
    page = follow_parse_redirect(run_cgi("oi", "/parse", "POST", "", "source=#{URI.encode_www_form(raw)}"), "oi")
    # the whole user text sits inside a fence one backtick longer than its own
    page.should contain "````crystal\nputs 1\n```\n# injected heading\n<script>x</script>\n````\n"
    # and, HTML-escaped, inside the editor's textarea
    page.should contain "<textarea name=\"source\" rows=\"12\" cols=\"70\">#{HTML.escape(raw)}</textarea>"
    outside = page.gsub(/<textarea.*?<\/textarea>/m, "").split("````").each_slice(2).map(&.first).join
    outside.should_not contain "<script>"
    fight = run_cgi("oi", "/battle", "GET", "src=#{URI.encode_www_form("main(\"M\") do\n  puts \"a | b <b>c</b> `d`\"\n  while true\n    sleep\n  end\nend\n")}&limit=300")
    fight.should contain "puts a &#124; b &lt;b&gt;c&lt;/b&gt; &#96;d&#96;"
  end

  it "bounds the request body and the source size" do
    big = "x" * 70_000
    run_cgi("oi", "/parse", "POST", "", "source=#{big}").should start_with "Status: 400 Bad Request"
    huge = "source=" + URI.encode_www_form("puts 1\n" * 4_000)
    run_cgi("oi", "/parse", "POST", "", huge).should contain "the limit is 20000"
    run_cgi("oi", "/parse", "GET", "source=puts+1").should contain "Nothing to parse"
  end

  it "answers 400 to invalid UTF-8 instead of crashing" do
    run_cgi("oi", "/parse", "POST", "", "source=\xff\xfe").should start_with "Status: 400 Bad Request"
    run_cgi("oi", "/battle", "GET", "r=\xff").should start_with "Status: 400 Bad Request"
    run_cgi("o", "/examples/\xff").should start_with "Status: 400 Bad Request"
  end

  it "keeps parse and battle for logged-in users, and says so up front" do
    # anonymous, nobody and the not-logged-in visitor hold read letters only
    ["anonymous", "nobody", ""].each do |who|
      run_cgi("oh", "/parse", "POST", "", "source=puts+1", user: who).should start_with "Status: 403 Forbidden\r\nContent-Type: text/x-markdown"
      run_cgi("oh", "/battle", "GET", "r=counter&r=target", user: who).should contain "[Log in](/login?g=%2Fext%2Frobots%2Fbattle)"
      run_cgi("oh", "/examples/target", user: who).should contain "# target\n"
      front = run_cgi("oh", "/", user: who)
      front.should_not contain "<form"
      front.should contain "[log in](/login?g=%2Fext%2Frobots)"
    end
    run_cgi("ohi", "/").should contain "<form"
    # a named user without check-in sees why, not a login link
    without = run_cgi("oh", "/battle", "GET", "r=counter&r=target")
    without.should start_with "Status: 403"
    without.should contain "check-in permission (`i`)"
    without.should_not contain "[Log in]"
    run_cgi("oh", "/").should contain "ask the maintainer"
    run_cgi("oh", "/").should_not contain "<form"
    # a developer as Fossil gives it (its effective set includes i), and admin
    run_cgi("eoihv", "/battle", "GET", "r=counter&r=target&limit=300").should contain "# Battle"
    # a literal v grants no i: FOSSIL_CAPABILITIES is already effective (with
    # o, so the whole-app check passes and the battle's own check refuses)
    run_cgi("ov", "/battle", "GET", "r=counter&r=target&limit=300").should contain "check-in permission (`i`)"
    run_cgi("a", "/battle", "GET", "r=counter&r=target&limit=300").should contain "# Battle"
  end

  it "shows a bounded derivation from the one parse, even on a budget error" do
    C::Parser.max_glyphs = 80_000
    begin
      posted = run_cgi("oi", "/parse", "POST", "", "source=" + URI.encode_www_form("puts " + "1+" * 400 + "1"))
      page = follow_parse_redirect(posted, "oi")
      page.should contain "**Parse error:** Program is too large to parse"
      page.should contain "passes elided"
      page.should contain "more)" # long lines cut
      page.lines.count { |l| l =~ /^\s+\d+ / }.should be <= 60
      page.size.should be < 60_000
    ensure
      C::Parser.max_glyphs = 2_000_000
    end
  end

  it "plays the replay at a chosen pace in cycles per second with growing trails" do
    page = run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000&cps=100")
    page.should contain "replay at 100 cycles per second (30.0 s)"
    page.should contain "dur=\"30.0s\""
    page.should contain "stroke-dashoffset"
    page.should contain "&cps=100&frame="
    run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000&cps=99999").should contain "replay at 20000 cycles per second"
    run_cgi("oi", "/battle", "GET", "r=counter&r=target&seed=3&limit=3000").should contain "replay at 300 cycles per second (10.0 s)"
  end

  it "runs a series of matches with a score table like crobots -m" do
    page = run_cgi("oi", "/battle", "GET", "r=counter&r=rabbit&seed=4&limit=3000&matches=3")
    page.should contain "# Series: counter vs rabbit"
    page.should contain "seeds 4 to 6"
    page.should contain "| counter |"
    page.lines.count { |l| l.starts_with?("| 1 |") || l.starts_with?("| 2 |") || l.starts_with?("| 3 |") }.should eq 3
    page.should contain "[replay](/ext/robots/battle?r=counter&r=rabbit&seed=5&limit=3000&cps=300&frame=0)"
    # the series work cap trims the number of matches
    capped = run_cgi("oi", "/battle", "GET", "r=counter&r=rabbit&seed=4&limit=500000&matches=10")
    capped.should contain "1 matches"
    capped.should contain "9 more dropped"
  end

  it "offers robots saved as wiki pages and battles them" do
    pages = {
      "robot/spinner" => "# Spinner\n\nTurns forever.\n\n```crystal\nmain(\"Spinner\") do\n  while true\n    drive(90, 30)\n  end\nend\n```\n",
      "robot/broken"  => "two blocks\n\n```\nputs 1\n```\n\n```\nputs 2\n```\n",
      "Home"          => "not a robot",
    }
    pages["robot/bad \"name\""] = "```\nputs 1\n```\n"
    pages["robot/huge"] = "```\n" + "puts 1\n" * 4_000 + "```\n"
    wiki = CrystalRobots::Web::WikiRobots.from_pages(pages)
    wiki.names.should eq ["broken", "huge", "spinner"] # the quoted name is not a robot name
    wiki.source("huge").should be_nil                  # over the source size cap
    wiki.source("spinner").not_nil!.should start_with "main(\"Spinner\")"
    wiki.source("broken").should be_nil
    wiki.source("Home").should be_nil
    env = {"PATH_INFO" => "/", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "ohij", "FOSSIL_USER" => "jkridner"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should contain "[spinner](/ext/robots/wiki/spinner)"
    reply.to_s.should contain "| Turns forever. |"
    reply.to_s.should contain "[fight](/ext/robots/battle?pick=spinner)"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/battle", "QUERY_STRING" => "pick=spinner"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should contain "value=\"spinner\" checked"
    reply.to_s.should_not contain "value=\"counter\" checked"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/battle", "QUERY_STRING" => "w=spinner&r=target&limit=1500"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should contain "# Battle: target vs spinner"
    reply.to_s.should contain "w=spinner"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/wiki/spinner"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should contain "# spinner"
    reply.to_s.should contain "Checks passed"
    reply.to_s.should contain "[Fight it against counter and rabbit](/ext/robots/battle?w=spinner&r=counter&r=rabbit)"
    reply.to_s.should contain "(/wikiedit?name=robot%2Fspinner)"
    # wiki reads need a login and the wiki-read capability
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/wiki/spinner", "FOSSIL_USER" => "anonymous", "FOSSIL_CAPABILITIES" => "ohj"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should start_with "Status: 403"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/", "FOSSIL_CAPABILITIES" => "oi"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should_not contain "Saved robots"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => "/battle", "QUERY_STRING" => "w=spinner&r=target&limit=300", "FOSSIL_CAPABILITIES" => "oi"}), reply)
    cgi.wiki = wiki
    cgi.serve
    reply.to_s.should contain "# Battle: target vs target" # w= ignored without wiki-read
  end

  describe "/wiki-robots.json" do
    it "lists every saved robot's name and source, for the browser editor's picker (Phase 6)" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      env = {"PATH_INFO" => "/wiki-robots.json", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner"}
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = wiki
      cgi.serve
      reply.to_s.should start_with "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n"
      json = JSON.parse(reply.to_s.split("\r\n\r\n", 2)[1])
      json.as_a.map { |r| r["name"].as_s }.sort.should eq wiki.names.sort
      json.as_a.find { |r| r["name"].as_s == "spinner" }.not_nil!["source"].as_s.should eq wiki.source("spinner")
    end

    it "needs a login with check-in permission, same as /wiki/<name>" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      env = {"PATH_INFO" => "/wiki-robots.json", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "ohj", "FOSSIL_USER" => "anonymous"}
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = wiki
      cgi.serve
      reply.to_s.should start_with "Status: 403"
    end

    it "needs the wiki-read capability, same as /wiki/<name>" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      env = {"PATH_INFO" => "/wiki-robots.json", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oi", "FOSSIL_USER" => "jkridner"}
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = wiki
      cgi.serve
      reply.to_s.should start_with "Status: 403"
    end
  end

  it "escapes names in Pikchr labels" do
    cgi = CrystalRobots::Web::CGI.new({} of String => String, IO::Memory.new)
    cgi.pikchr_text(%q(a "quoted" \ name)).should eq %q(a \"quoted\" \\ name)
    cgi.pikchr_text("x" * 100).size.should eq 40
  end

  it "unwraps headings so rotations take the short way round" do
    cgi = CrystalRobots::Web::CGI.new({} of String => String, IO::Memory.new)
    cgi.unwrap([350, 10, 20, 200, 190]).should eq [350, 370, 380, 560, 550]
    cgi.unwrap([-10, -350]).should eq [-10, 10]
  end

  it "serves the embedded API docs inside the Fossil chrome, or says they were not built" do
    if CrystalRobots::Web::Docs.built?
      run_cgi("oh", "/docs").should start_with "Status: 302 Found\r\nLocation: /ext/robots/docs/index.html"
      index = run_cgi("oh", "/docs/index.html")
      index.should start_with "Status: 200 OK\r\nContent-Type: text/html"
      index.should contain "<div class='fossil-doc' data-title='crystal-robots"
      index.should_not contain "<script"
      index.should_not contain "<input"
      index.should contain "types-list"
      page = run_cgi("oh", "/docs/CrystalRobots/Compiler/Parser.html")
      page.should contain "data-title='CrystalRobots::Compiler::Parser'"
      page.should contain "One reduction pass"                             # the doc comment survives
      run_cgi("oh", "/docs/css/style.css").should start_with "Status: 404" # replaced by inline styles
      run_cgi("oh", "/docs/js/doc.js").should start_with "Status: 404"
      run_cgi("oh", "/docs/../secret").should start_with "Status: 404"
      run_cgi("oh", "/").should contain "[API reference](/ext/robots/docs/index.html)"
    else
      run_cgi("oh", "/docs").should start_with "Status: 404"
      run_cgi("oh", "/docs").should contain "build-docs"
    end
    run_cgi("oh", "/docs/nope.html").should start_with "Status: 404"
  end

  it "reports version and check-in" do
    v = run_cgi("oh", "/version")
    v.should contain "crystal-robots #{CrystalRobots::VERSION} (check-in "
    CrystalRobots.checkin_short.size.should be <= 10
    run_cgi("oh", "/").should contain "check-in `#{CrystalRobots.checkin_short}`"
  end

  it "parses wiki artifacts from the single SQL read" do
    artifact = "D 2026-09-10T23:46:09.118\nL robot/turret\nN text/x-markdown\nU agent-claude\nW 12\n# Turret\n\nhi\nZ 0123456789abcdef0123456789abcdef\n"
    CrystalRobots::Web::WikiRobots.wiki_text(artifact).should eq "# Turret\n\nhi"
    CrystalRobots::Web::WikiRobots.wiki_text("D 1\nL robot/x\nW 0\n\nZ 0123456789abcdef0123456789abcdef\n").should be_nil
  end

  it "splits SQL rows at the LAST space, so a robot name with a space in it does not break the listing" do
    text = "```\nmain(\"Wall Hugger\") do\n  drive(0, 30)\nend\n```\n"
    artifact = "D 2026-09-11T00:00:00.000\nL robot/wall hugger\nN text/x-markdown\nU agent-claude\nW #{text.bytesize}\n#{text}\nZ 0123456789abcdef0123456789abcdef\n"
    live_row = "robot/wall hugger #{artifact.to_slice.hexstring}"
    # a deleted page keeps its tag but its latest artifact has an empty W
    # payload; it must not appear as a robot, and it must not break the row
    # before or after it either.
    deleted = "D 2026-09-11T00:01:00.000\nL robot/old design\nW 0\n\nZ 0123456789abcdef0123456789abcdef\n"
    deleted_row = "robot/old design #{deleted.to_slice.hexstring}"
    pages, unreadable = CrystalRobots::Web::WikiRobots.parse_rows("#{live_row}\n#{deleted_row}\n")
    unreadable.should be_empty
    pages.keys.should eq ["wall hugger"]
    pages["wall hugger"].should eq text
    wiki = CrystalRobots::Web::WikiRobots.new(pages)
    wiki.names.should eq ["wall hugger"]
    wiki.source("wall hugger").not_nil!.should contain "Wall Hugger"
    env = {"PATH_INFO" => "/", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "ohij", "FOSSIL_USER" => "jkridner"}
    [
      {"/", ""},
      {"/battle", "w=wall+hugger&r=target&limit=300"},
      {"/wiki/wall%20hugger", ""},
    ].each do |(p, qs)|
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env.merge({"PATH_INFO" => p, "QUERY_STRING" => qs}), reply)
      cgi.wiki = wiki
      cgi.serve
      reply.to_s.should start_with "Status: 200"
    end
  end

  it "re-roots links under a session preview path" do
    reply = run_cgi("oi", "/", "GET", "", "", "/crystal-robots/ext/preview/session-abc")
    reply.should contain "[counter.cr](/ext/preview/session-abc/examples/counter)"
    # raw HTML is not rewritten by Fossil, so the form needs the full path
    reply.should contain "action=\"/crystal-robots/ext/preview/session-abc/parse\""
  end

  describe "/tournament" do
    it "shows big checkboxes for examples and saved robots, with an everyone link and a Start button" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      form = run_tournament("oij", "", wiki)
      form.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown\r\n\r\n# Tournament"
      form.should contain "name=\"r\" value=\"counter\""
      form.should contain "name=\"w\" value=\"spinner\""
      form.should contain "Check everyone"
      form.should contain "<button type=\"submit\""
      form.should_not contain "disabled"
      form.should contain "<details><summary>More choices</summary>"
      form.should_not contain "<script"
    end

    it "gives read-only users the picker with Start disabled and a plain-word note, and refuses an actual run" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      form = run_tournament("oh", "", wiki)
      form.should contain "name=\"r\" value=\"counter\""
      form.should contain "<button type=\"submit\" disabled"
      form.should contain "Running a tournament needs check-in permission (`i`)"
      run = run_tournament("oh", "r=counter&r=rabbit&r=rook&seed=1", wiki)
      run.should start_with "Status: 403"
      # an anonymous/not-logged-in visitor sees a log-in note instead
      anon = run_tournament("oh", "", wiki, user: "anonymous")
      anon.should contain "[log in]"
    end

    it "rejects fewer than 3 robots and a saved robot with no code block, in plain words" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS.merge({"robot/broken" => "two blocks\n\n```\nputs 1\n```\n\n```\nputs 2\n```\n"}))
      few = run_tournament("oij", "r=counter&r=rabbit&seed=1", wiki)
      few.should contain "Pick at least 3 robots to start a tournament."
      broken = run_tournament("oij", "r=counter&r=rabbit&w=broken&seed=1", wiki)
      broken.should contain "broken has no code block yet."
    end

    it "shows the tournament's shareable link and a Start round 1 button before any fight runs" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      link_page.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown\r\n\r\n# Tournament"
      link_page.should contain "/ext/robots/tournament?r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page.should contain "Start round 1"
      link_page.should_not contain "### Pool"
      link_page.should_not contain "pikchr"
      link_page.should_not contain "```"
    end

    it "re-roots every link correctly under a preview path: Markdown links stay under /ext/ (Fossil prefixes them with the repo root), raw href/action attributes carry the full script path (Fossil leaves raw HTML untouched)" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      script = "/crystal-robots/ext/preview/task-9"

      designer = run_tournament("oij", "", wiki, script: script)
      designer.scan(/\]\(([^)]+)\)/).each { |m| m[1].should start_with "/ext/" }
      designer.scan(/(?:href|action)="([^"]+)"/).each { |m| m[1].should start_with "/crystal-robots/ext/" }

      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki, script: script)
      link_page.scan(/\]\(([^)]+)\)/).each { |m| m[1].should start_with "/ext/" }
      link_page.scan(/(?:href|action)="([^"]+)"/).each { |m| m[1].should start_with "/crystal-robots/ext/" }
      # with no FOSSIL_URL there is no trusted origin, so the shareable link's text is its full path, never a localhost URL
      link_page.should contain "[/crystal-robots/ext/preview/task-9/tournament?#{query}]"
      link_page.should_not contain "localhost"

      pools = run_start_round1(link_page, "oij", wiki, script: script)
      pools.scan(/\]\(([^)]+)\)/).each { |m| m[1].should start_with "/ext/" }
      pools.scan(/(?:href|action)="([^"]+)"/).each { |m| m[1].should start_with "/crystal-robots/ext/" }
    end

    it "round-trips the URL: the same query always replays the same stage, and the run-next-round link carries the advancing state forward" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      pools = run_start_round1(link_page, "oij", wiki)
      pools.should contain "The pools are done."
      again = run_start_round1(link_page, "oij", wiki)
      again.should eq pools      # same URL, same result: no hidden state
      pools.should contain "mv=" # the run-next-round link carries the decided outcomes forward
      pools.should_not contain "pool="
      pools.should_not contain "rnd="

      round1 = run_next_round(pools, "oij", wiki)
      round1.should contain "mv=" # carried through (replayed for free), not recomputed with new fights
      round1.should_not contain "The pools are done."

      # the link that plays this round again (same slots, same resume seed) reproduces it exactly
      link = pools.lines.find { |l| l.includes?("Run next round") }.not_nil!
      url = link.match(/\]\((.*?)\)/).not_nil![1]
      replay_query = url.split("?", 2)[1]
      round1_again = run_tournament("oij", replay_query, wiki)
      round1_again.should eq round1
    end

    it "plays a full 8-robot tournament to a champion across one-round-per-request pages, with no JS tag anywhere" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&r=target&r=test&w=spinner&w=zigzag&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      page = run_start_round1(link_page, "oij", wiki)
      pages = [page]

      stages = 0
      until page.includes?("wins the Tournament")
        stages += 1
        stages.should be <= 6 # 2 pools -> semifinal -> final is 3 stages; this is a generous ceiling
        page = run_next_round(page, "oij", wiki)
        pages << page
      end

      pages.each do |p|
        p.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown\r\n\r\n"
        p.should contain "[Back](/ext/robots)"
        p.should_not contain "<script"
      end
      pages.first.should contain "### Pool A:"
      pages.first.should contain "### Pool B:"

      final = pages.last
      final.should contain "wins the Tournament"
      final.should contain "```pikchr\nCUP:"   # the trophy picture
      final.should contain "```pikchr\nboxwid" # the ladder picture
      final.should contain "### Final"
      final.should contain "[replay](/ext/robots/battle?" # every fight links to its replay
      final.should_not contain "Run next round"           # nothing left to do
      final.should contain "arrow from RD"                # bracket arrows connect each round to the next
      final.should contain ".s to CH.n"                   # ...and the final round to the champion
    end

    it "round-trips through the outcome string: the same link replays with no new fights and reproduces the exact same page" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      pools = run_start_round1(link_page, "oij", wiki)

      link = pools.lines.find { |l| l.includes?("Run next round") }.not_nil!
      mv_query = link.match(/\]\((.*?)\)/).not_nil![1].split("?", 2)[1]
      mv_query.should match(/(^|&)mv=[abt]+(&|$)/) # a compact letters-only outcome string, not a serialized blob

      first = run_tournament("oij", mv_query, wiki)
      second = run_tournament("oij", mv_query, wiki)
      first.should eq second # a pure function of entrants + seed + limit + outcomes: no hidden state
    end

    it "keeps every link comfortably under Fossil's request-line limit for an 11-robot tournament" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS.merge({
        "robot/orbiter" => "```crystal\nmain(\"Orbiter\") do\n  while true\n    drive(0, 20)\n  end\nend\n```\n",
        "robot/dodger"  => "```crystal\nmain(\"Dodger\") do\n  while true\n    drive(180, 25)\n  end\nend\n```\n",
        "robot/charger" => "```crystal\nmain(\"Charger\") do\n  while true\n    drive(270, 35)\n  end\nend\n```\n",
      }))
      query = "r=counter&r=rabbit&r=rook&r=sniper&r=target&r=test&w=spinner&w=zigzag&w=orbiter&w=dodger&w=charger&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      page = run_start_round1(link_page, "oij", wiki)
      pages = [link_page, page]

      stages = 0
      until page.includes?("wins the Tournament")
        stages += 1
        stages.should be <= 5 # 1 pool stage + up to 3 bracket rounds; a generous ceiling
        page = run_next_round(page, "oij", wiki)
        pages << page
      end

      links = pages.flat_map { |p| p.scan(/\]\(([^)]+)\)/).map { |m| m[1] } + p.scan(/href="([^"]+)"/).map { |m| m[1] } }
      tournament_links = links.select { |l| l.includes?("/tournament") }
      tournament_links.should_not be_empty
      tournament_links.each { |l| l.bytesize.should be < 1500 }
    end

    it "builds the shareable link from Fossil's configured base, never the client's Host header" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      hostile_host = "evil.example](http://evil.example/pwned)[click here"
      env = {
        "GATEWAY_INTERFACE" => "CGI/1.1", "REQUEST_METHOD" => "GET", "PATH_INFO" => "/tournament",
        "QUERY_STRING" => query, "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner",
        "HTTP_HOST" => hostile_host,
      }
      reply = IO::Memory.new
      cgi = CrystalRobots::Web::CGI.new(env, reply)
      cgi.wiki = wiki
      cgi.serve
      page = reply.to_s
      page.should_not contain "evil.example"                                                   # the hostile header never reaches the page at all
      page.should_not contain "localhost"                                                      # no made-up origin either
      page.should contain "[/ext/robots/tournament?#{query}](/ext/robots/tournament?#{query})" # just the link, which the browser makes absolute

      reply2 = IO::Memory.new
      cgi2 = CrystalRobots::Web::CGI.new(env.merge({"FOSSIL_URL" => "https://robots.example.org/crystal-robots"}), reply2)
      cgi2.wiki = wiki
      cgi2.serve
      page2 = reply2.to_s
      page2.should_not contain "evil.example"
      page2.should contain "https://robots.example.org/ext/robots/tournament?#{query}" # uses the configured base, ignoring Host entirely
    end

    it "falls back to a plain-word note instead of a Check-everyone link too long for Fossil's request line" do
      pages = {} of String => String
      # realistic saved-robot names, long enough that 60 of them push the
      # "everyone" link (every example plus every saved robot) well past
      # TOURNAMENT_LINK_MAX_BYTES, same as the trunk-ops gate report found
      # happens around 40 saved robots with ordinary names.
      60.times { |i| pages["robot/saved-robot-number-#{i}-for-load-test"] = "```crystal\nmain(\"R#{i}\") do\n  while true\n    drive(0, 10)\n  end\nend\n```\n" }
      wiki = CrystalRobots::Web::WikiRobots.from_pages(pages)
      form = run_tournament("oij", "", wiki)
      form.should_not contain "Check everyone"
      form.should contain "Too many robots for one link; pick them by hand."
      (form.scan(/\]\(([^)]+)\)/).map { |m| m[1] } + form.scan(/href="([^"]+)"/).map { |m| m[1] }).each do |link|
        link.bytesize.should be < 1800
      end
    end

    it "refuses to crown a champion when mv= is tampered, even though the tampered string is internally consistent" do
      wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
      query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
      link_page = run_tournament("oij", query, wiki)
      pools = run_start_round1(link_page, "oij", wiki)
      semifinal_done = run_next_round(pools, "oij", wiki)
      semifinal_done.should_not contain "wins the Tournament"

      link = semifinal_done.lines.find { |l| l.includes?("Run next round") }.not_nil!
      url = link.match(/\]\((.*?)\)/).not_nil![1]
      mv = url.match(/mv=([abt]+)/).not_nil![1]
      tampered = mv[0...-1] + (mv[-1] == 'a' ? "b" : "a") # flip the last recorded bracket outcome, not a pool one
      tampered_query = url.split("?", 2)[1].sub("mv=#{mv}", "mv=#{tampered}")

      result = run_tournament("oij", tampered_query, wiki)
      result.should contain "This link was changed"
      result.should_not contain "wins the Tournament"
    end
  end

  describe "robot API reference panel" do
    it "documents every builtin the interpreter table registers, not a hand-picked list" do
      registered = CrystalRobots::Compiler::Interpreter.builtin_names
      registered.should_not be_empty
      # the doc table's keys must match the interpreter's dispatch table exactly:
      # nothing registered goes undocumented, nothing documented is make-believe
      CrystalRobots::Web::RobotAPI::ENTRIES.keys.sort.should eq registered.sort
    end

    it "renders the panel, with every registered builtin, served through the Fossil skin on both pages" do
      registered = CrystalRobots::Compiler::Interpreter.builtin_names
      parse = run_cgi("oi", "/parse")
      parse.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown"
      parse.should contain "<details class=\"robot-api\">"
      parse.should contain "<summary><strong>Robot API reference</strong>"
      battle = run_cgi("oi", "/battle")
      battle.should start_with "Status: 200 OK\r\nContent-Type: text/x-markdown"
      battle.should contain "<details class=\"robot-api\">"
      [parse, battle].each do |page|
        registered.each do |name|
          page.should contain "<code>#{CrystalRobots::Web::RobotAPI::ENTRIES[name].signature}</code>"
        end
        # collapsible via <details>/<summary> only, no script (Fossil's CSP forbids it)
        page.should_not contain "<script"
        # grouped under the plain-verb headings
        page.should contain "Sense — look around"
        page.should contain "Move — get going"
        page.should contain "Shoot — fire your cannon"
        page.should contain "Math — work out the numbers"
        page.should contain "Output — leave yourself a note"
        # each entry links back to the language reference page
        page.should contain "href=\"/ext/robots/docs\""
        # a cycle cost and a one-line example for every entry
        page.scan(/Costs \d+ cycles\./).size.should eq registered.size
      end
    end
  end
end

# OCX's app page runs the installed release at /ext/ocx2-cgi/app/NAME with
# only the request's fields: FOSSIL_URI is the repository's address and
# PATH_INFO the whole path, with no SCRIPT_NAME or GATEWAY_INTERFACE.
private def app_env(path : String, caps = "oh", user = "jkridner", method = "GET", query = "") : Hash(String, String)
  {"FOSSIL_URI" => "/crystal-robots", "PATH_INFO" => path, "REQUEST_METHOD" => method,
   "QUERY_STRING" => query, "FOSSIL_CAPABILITIES" => caps, "FOSSIL_USER" => user}
end

describe "CrystalRobots::Web::CGI under OCX's app page" do
  it "gives a tournament's share link under the app page, with no localhost, since OCX passes no FOSSIL_URL" do
    query = "r=counter&r=rabbit&r=rook&r=sniper&seed=1&limit=30000"
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(app_env("/ext/ocx2-cgi/app/crystal-robots/tournament", "oij", query: query).merge({"HTTP_HOST" => "evil.example"}), reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.from_pages(SAVED_ROBOTS)
    cgi.serve
    page = reply.to_s
    page.should_not contain "localhost"
    page.should_not contain "evil.example"
    page.should contain "[/crystal-robots/ext/ocx2-cgi/app/crystal-robots/tournament?#{query}](/ext/ocx2-cgi/app/crystal-robots/tournament?#{query})"
  end

  it "takes its base from FOSSIL_URI and the path after /app/NAME, as the server gives it" do
    {"/app/crystal-robots/tournament", "/ext/ocx2-cgi/app/crystal-robots/tournament"}.each do |path|
      cgi = CrystalRobots::Web::CGI.new(app_env(path), IO::Memory.new)
      cgi.app.should eq({"crystal-robots", "/tournament"})
      cgi.path.should eq "tournament"
      cgi.link_base.should eq "/ext/ocx2-cgi/app/crystal-robots"
      cgi.form_base.should eq "/crystal-robots/ext/ocx2-cgi/app/crystal-robots"
    end
  end

  it "serves the overview at the app's own address" do
    reply = IO::Memory.new
    CrystalRobots::Web::CGI.new(app_env("/app/crystal-robots"), reply).serve
    page = reply.to_s
    page.should_not start_with "Status: 4"
    page.should_not start_with "Status: 5"
    page.should contain "/ext/ocx2-cgi/app/crystal-robots/"
    page.should_not contain "/ext/crystal-robots/"
  end

  it "sends Fossil's login back to the page under the repository, not the full address" do
    cgi = CrystalRobots::Web::CGI.new(app_env("/app/crystal-robots/battle", user: "nobody"), IO::Memory.new)
    cgi.login_link.should eq "/login?g=ext%2Focx2-cgi%2Fapp%2Fcrystal-robots%2Fbattle"
    cgi.login_link("").should eq "/login?g=ext%2Focx2-cgi%2Fapp%2Fcrystal-robots"
  end

  it "redirects within the app, by its full address" do
    reply = IO::Memory.new
    CrystalRobots::Web::CGI.new(app_env("/app/crystal-robots/docs"), reply).serve
    if CrystalRobots::Web::Docs.built?
      reply.to_s.should contain "Location: /crystal-robots/ext/ocx2-cgi/app/crystal-robots/docs/index.html"
    else
      reply.to_s.should contain "(/ext/ocx2-cgi/app/crystal-robots)"
    end
  end

  it "keeps Fossil's own /ext as it was" do
    env = {"GATEWAY_INTERFACE" => "CGI/1.1", "SCRIPT_NAME" => "/crystal-robots/ext/robots", "FOSSIL_URI" => "/crystal-robots",
           "PATH_INFO" => "/app/x", "REQUEST_METHOD" => "GET"}
    cgi = CrystalRobots::Web::CGI.new(env, IO::Memory.new)
    cgi.app.should be_nil
    cgi.path.should eq "app/x"
    cgi.link_base.should eq "/ext/robots"
  end
end

describe "CrystalRobots::Web::CGI refusing a viewer who may not read" do
  it "links to Fossil's login under the repository's address, since raw HTML is not prefixed" do
    reply = IO::Memory.new
    CrystalRobots::Web::CGI.new(app_env("/app/crystal-robots", caps: "", user: "nobody"), reply).serve
    reply.to_s.should contain %(href="/crystal-robots/login?g=ext%2Focx2-cgi%2Fapp%2Fcrystal-robots")
    ext = {"GATEWAY_INTERFACE" => "CGI/1.1", "SCRIPT_NAME" => "/crystal-robots/ext/robots", "PATH_INFO" => "/battle",
           "REQUEST_METHOD" => "GET", "FOSSIL_CAPABILITIES" => ""}
    reply = IO::Memory.new
    CrystalRobots::Web::CGI.new(ext, reply).serve
    reply.to_s.should contain %(href="/crystal-robots/login?g=)
  end
end

describe "CrystalRobots::Web::CGI saved-robot read failures" do
  it "gives fossil a private home folder, made with mode 0700, and reuses it" do
    parent = File.tempname("fossil-home", nil)
    Dir.mkdir(parent)
    begin
      home = File.join(parent, "home")
      CrystalRobots::Web::WikiRobots.private_dir(home).should eq(home)
      (File.info(home).permissions.value & 0o777).should eq(0o700)
      CrystalRobots::Web::WikiRobots.private_dir(home).should eq(home)
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "refuses a home folder anyone else can use, a link, or a file, and says why" do
    parent = File.tempname("fossil-home", nil)
    Dir.mkdir(parent)
    begin
      open = File.join(parent, "open")
      Dir.mkdir(open)
      File.chmod(open, 0o755)
      refusal = CrystalRobots::Web::WikiRobots.private_dir(open)
      refusal.should be_a(CrystalRobots::Web::WikiRobots::QueryError)
      refusal.as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("has mode 755, not 700")
      # A new folder under a umask that clears the owner's write bit comes
      # out 0500: refused, not chmod'ed to 0700. The umask is the process's,
      # so it is restored at once.
      narrow = File.join(parent, "narrow")
      saved = LibC.umask(0o277)
      made = begin
        CrystalRobots::Web::WikiRobots.private_dir(narrow)
      ensure
        LibC.umask(saved)
      end
      made.as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("has mode 500, not 700")
      File.chmod(narrow, 0o700)
      link = File.join(parent, "link")
      inner = File.join(parent, "inner")
      Dir.mkdir(inner, 0o700)
      File.symlink(inner, link)
      CrystalRobots::Web::WikiRobots.private_dir(link).as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("is not a folder")
      file = File.join(parent, "file")
      File.write(file, "")
      CrystalRobots::Web::WikiRobots.private_dir(file).as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("is not a folder")
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "refuses a home folder whose parent others can write without the sticky bit, and accepts a sticky one" do
    parent = File.tempname("fossil-home", nil)
    Dir.mkdir(parent)
    begin
      File.chmod(parent, 0o777)
      home = File.join(parent, "home")
      refusal = CrystalRobots::Web::WikiRobots.private_dir(home)
      refusal.as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("has mode 777, writable by others and not sticky")
      Dir.exists?(home).should be_false
      File.chmod(parent, 0o775)
      CrystalRobots::Web::WikiRobots.private_dir(home).as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("has mode 775, writable by others and not sticky")
      linked = File.tempname("fossil-home-link", nil)
      File.symlink(parent, linked)
      begin
        CrystalRobots::Web::WikiRobots.private_dir(File.join(linked, "home")).as(CrystalRobots::Web::WikiRobots::QueryError).message.should contain("its parent #{linked} is not a folder")
      ensure
        File.delete(linked)
      end
      File.chmod(parent, 0o1777)
      CrystalRobots::Web::WikiRobots.private_dir(home).should eq(home)
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "quotes a failing program's own stderr and exit status, not just the status" do
    # crystal stands in for fossil: the gate's root has no fossil, and the
    # code under test is the same for any program that fails on stderr.
    refusal = CrystalRobots::Web::WikiRobots.run("crystal", ["no-such-command"])
    message = refusal.as(CrystalRobots::Web::WikiRobots::QueryError).message
    message.should start_with("crystal no-such-command: ")
    message.should contain("unknown command: no-such-command")
    message.should end_with("(exit 1)")
    CrystalRobots::Web::WikiRobots.run("crystal", ["--version"]).as(String).should contain("Crystal")
  end

  it "keeps all of a long stderr for the log, and cuts only the page's text, after redacting" do
    long = "x" * 2000
    message = CrystalRobots::Web::WikiRobots.run("crystal", [long]).as(CrystalRobots::Web::WikiRobots::QueryError).message
    message.should contain(long)
    quote = CrystalRobots::Web::WikiRobots::STDERR_QUOTE
    shown = CrystalRobots::Web::WikiRobots.page_text(message, {} of String => String)
    shown.size.should eq(quote + 2)
    shown.should end_with(" …")
    # A path near the cut is replaced before cutting, so no part of it shows.
    path = "/srv/fossil/" + "r" * 40 + ".fossil"
    at_edge = "e" * (quote - 20) + path
    CrystalRobots::Web::WikiRobots.page_text(at_edge, {path => "<repository>"}).should eq("e" * (quote - 20) + "<repository>")
  end

  it "logs at most one line, naming any fossil it falls back to" do
    # What this machine gives depends on where the specs run: a fossil
    # ancestor found cleanly (a Fossil hook) logs nothing; otherwise one line
    # names the fossil returned. fossil_note's example pins each wording.
    log = IO::Memory.new
    chosen = CrystalRobots::Web::WikiRobots.fossil_program(log)
    lines = log.to_s.lines
    if lines.empty?
      File.basename(chosen).should eq("fossil")
    else
      lines.size.should eq(1)
      lines.first.should start_with("crystal-robots: saved robots: ")
      lines.first.should contain(chosen)
    end
  end

  it "finds a fossil ancestor past one it can't read, and reports a read that stops the walk" do
    readlink = ->(path : String) do
      case path
      when "/proc/100/exe" then raise File::AccessDeniedError.new("Permission denied", file: path)
      when "/proc/50/exe"  then "/usr/bin/fossil"
      else                      "/bin/sh"
      end
    end
    stat = ->(path : String) do
      case path
      when "/proc/100/stat" then "100 (crystal-robots) S 50 1 1"
      when "/proc/7/stat"   then raise File::AccessDeniedError.new("Permission denied", file: path)
      else                       "1 (init) S 0 0 0"
      end
    end
    found, unread, _ = CrystalRobots::Web::WikiRobots.ancestor_fossil("100", readlink, stat)
    found.should eq("/usr/bin/fossil")
    unread.size.should eq(1)
    unread.first.should start_with("/proc/100/exe: ")
    # A stat that can't be read ends the walk, and says so.
    found, unread, _ = CrystalRobots::Web::WikiRobots.ancestor_fossil("7", readlink, stat)
    found.should be_nil
    unread.size.should eq(1)
    unread.first.should start_with("/proc/7/stat: ")
    # A process that exits mid-read raises IO::Error, not File::Error: also
    # recorded, with its message.
    gone = ->(_path : String) { raise IO::Error.new("No such process"); "" }
    found, unread, _ = CrystalRobots::Web::WikiRobots.ancestor_fossil("100", readlink, gone)
    found.should be_nil
    unread.should eq(["/proc/100/exe: Permission denied", "/proc/100/stat: No such process"])
  end

  it "notices a running fossil whose file was deleted or replaced, and says its path may be gone or another version" do
    readlink = ->(path : String) { path == "/proc/100/exe" ? "/usr/bin/fossil (deleted)" : "/bin/sh" }
    stat = ->(_path : String) { "1 (init) S 0 0 0" }
    found, unread, replaced = CrystalRobots::Web::WikiRobots.ancestor_fossil("100", readlink, stat)
    {found, unread, replaced}.should eq({"/usr/bin/fossil", [] of String, true})
    chosen, note = CrystalRobots::Web::WikiRobots.fossil_note(found, unread, true, replaced) { {"unused", "unused"} }
    chosen.should eq("/usr/bin/fossil")
    note.should eq("crystal-robots: saved robots: the running fossil's file was deleted or replaced since it started; using /usr/bin/fossil, which may now be missing or a different version")
    # A path holding a line break still gives one line.
    _, note = CrystalRobots::Web::WikiRobots.fossil_note("/opt/build\n42/fossil", [] of String, true, true) { {"unused", "unused"} }
    note.not_nil!.lines.size.should eq(1)
    note.not_nil!.should contain("/opt/build\\n42/fossil")
    # Not replaced: found cleanly, nothing to say.
    readlink = ->(path : String) { path == "/proc/100/exe" ? "/usr/bin/fossil" : "/bin/sh" }
    found, unread, replaced = CrystalRobots::Web::WikiRobots.ancestor_fossil("100", readlink, stat)
    replaced.should be_false
    CrystalRobots::Web::WikiRobots.fossil_note(found, unread, true, replaced) { {"unused", "unused"} }.should eq({"/usr/bin/fossil", nil})
  end

  it "logs nothing for a cleanly found ancestor fossil, and says exactly what happened otherwise" do
    fallback = {"/usr/bin/fossil", "from PATH"}
    note = ->(found : String?, unread : Array(String), walked : Bool) do
      CrystalRobots::Web::WikiRobots.fossil_note(found, unread, walked) { fallback }
    end
    note.call("/opt/fossil", [] of String, true).should eq({"/opt/fossil", nil})
    note.call("/opt/fossil", ["/proc/9/exe: denied"], true).should eq(
      {"/opt/fossil", "crystal-robots: saved robots: using ancestor /opt/fossil (couldn't read /proc/9/exe: denied)"})
    note.call(nil, [] of String, true).should eq(
      {"/usr/bin/fossil", "crystal-robots: saved robots: no fossil among the ancestors searched (the nearest 8, short of PID 1); using /usr/bin/fossil (from PATH)"})
    note.call(nil, ["/proc/7/stat: denied"], true).should eq(
      {"/usr/bin/fossil", "crystal-robots: saved robots: no fossil found among the ancestors that could be read (couldn't read /proc/7/stat: denied); using /usr/bin/fossil (from PATH)"})
    note.call(nil, [] of String, false).should eq(
      {"/usr/bin/fossil", "crystal-robots: saved robots: no ancestor lookup on this system; using /usr/bin/fossil (from PATH)"})
  end

  it "refuses a home folder it can't make, naming the folder" do
    missing = File.join(File.tempname("fossil-home", nil), "home")
    refusal = CrystalRobots::Web::WikiRobots.private_dir(missing)
    refusal.as(CrystalRobots::Web::WikiRobots::QueryError).message.should start_with("Fossil's home folder #{missing}: ")
  end

  it "finds a tmpfs for fossil's home folder on this host" do
    CrystalRobots::Web::WikiRobots.fossil_home.should be_a(String)
  end

  it "reports a failed fossil sql as the read's error instead of raising" do
    file = File.tempfile("not-a-repository", ".fossil")
    begin
      file.print("not a Fossil repository")
      file.flush
      log = IO::Memory.new
      robots = CrystalRobots::Web::WikiRobots.for_repository(file.path, log)
      error = robots.error.not_nil!
      error.should start_with("fossil sql: ")
      error.should_not contain(file.path)
      robots.names.should be_empty
      # The log has the whole text, path and all.
      log.to_s.lines.count(&.starts_with?("crystal-robots: saved robots: fossil sql: ")).should eq(1)
      if Process.find_executable("fossil")
        # Fossil ran and refused: its own words, with the path as <repository>.
        error.should eq("fossil sql: not a valid repository: <repository> (exit 1)")
        log.to_s.should contain(file.path)
      end
    ensure
      file.delete
    end
  end

  it "shows a refusal with the repository, Fossil's home folder and the fossil program taken out" do
    paths = CrystalRobots::Web::WikiRobots.layout("/srv/fossil/robots.fossil", "/opt/tools/bin/fossil")
    said = "fossil sql: not a valid repository: /srv/fossil/robots.fossil; " \
           "cannot write /dev/shm/crystal-robots-fossil/.fossil; " \
           "Error executing process: '/opt/tools/bin/fossil' (exit 1)"
    CrystalRobots::Web::WikiRobots.page_text(said, paths).should eq(
      "fossil sql: not a valid repository: <repository>; cannot write <work>/.fossil; " \
      "Error executing process: '<fossil>' (exit 1)")
    # Paths are replaced wherever they occur: SQLite's files beside the
    # repository, a path ending a sentence, and the repository's folder.
    CrystalRobots::Web::WikiRobots.page_text("cannot open /srv/fossil/robots.fossil-journal", paths).should eq("cannot open <repository>-journal")
    CrystalRobots::Web::WikiRobots.page_text("not a valid repository: /srv/fossil/robots.fossil.", paths).should eq("not a valid repository: <repository>.")
    CrystalRobots::Web::WikiRobots.page_text("cannot write /srv/fossil/other.db", paths).should eq("cannot write <repository-folder>/other.db")
    # A repository at the top of the tree leaves "/" alone.
    CrystalRobots::Web::WikiRobots.layout("/r.fossil", "fossil").has_key?("/").should be_false
    # One pass: a replacement word is never rewritten by a later path, even
    # one it contains ("repo" in "<repository>").
    CrystalRobots::Web::WikiRobots.page_text("open /r/x.fossil (exit 1)", {"/r/x.fossil" => "<repository>", "repo" => "<R>"}).should eq("open <repository> (exit 1)")
    # A relative repository's bare folder isn't listed, so a folder named
    # "exit" can't touch "(exit 1)"; nor is ".".
    relative = CrystalRobots::Web::WikiRobots.layout("exit/x.fossil", "fossil")
    relative.has_key?("exit").should be_false
    CrystalRobots::Web::WikiRobots.page_text("bad exit/x.fossil (exit 1)", relative).should eq("bad <repository> (exit 1)")
    CrystalRobots::Web::WikiRobots.layout("x.fossil", "fossil").has_key?(".").should be_false
    # A plain `fossil` (found on PATH) is a word, not a path, and is kept.
    CrystalRobots::Web::WikiRobots.layout("/r.fossil", "fossil").has_key?("fossil").should be_false
  end

  it "shows the repository as <repository> when Fossil names it by its resolved path" do
    real = File.tempname("robots", ".fossil")
    link = File.tempname("robots-link", ".fossil")
    File.write(real, "")
    File.symlink(real, link)
    begin
      paths = CrystalRobots::Web::WikiRobots.layout(link, "fossil")
      CrystalRobots::Web::WikiRobots.page_text("not a valid repository: #{File.realpath(real)}", paths).should eq("not a valid repository: <repository>")
      if Process.find_executable("fossil")
        # Fossil names the file it was given: the resolved one, not the link.
        File.write(real, "not a Fossil repository")
        log = IO::Memory.new
        robots = CrystalRobots::Web::WikiRobots.for_repository(link, log)
        log.to_s.should contain("not a valid repository: #{File.realpath(real)}")
        log.to_s.should_not contain(link)
        robots.error.should eq("fossil sql: not a valid repository: <repository> (exit 1)")
      end
    ensure
      File.delete(link)
      File.delete(real)
    end
  end

  it "answers with the 500 page for viewers who would see saved robots" do
    env = {"REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "QUERY_STRING" => "", "SCRIPT_NAME" => "/ext/robots",
           "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.failed("fossil sql: exit 1")
    cgi.serve
    reply.to_s.should eq "Status: 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\n500 Internal Server Error: saved robots: fossil sql: exit 1\n"

    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env.merge({"FOSSIL_CAPABILITIES" => "oi"}), reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.failed("fossil sql: exit 1")
    cgi.serve
    reply.to_s.should start_with "Status: 200 OK\r\n"
  end

  # Codex's review of 6ec1d26155: the 500 page answers exactly the requests
  # that read the saved robots, as the raised error used to.
  it "leaves a battle of built-in robots alone when the saved robots can't be read" do
    env = {"REQUEST_METHOD" => "GET", "PATH_INFO" => "/battle", "QUERY_STRING" => "r=counter&r=rabbit&limit=1500",
           "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.failed("fossil sql: exit 1")
    cgi.serve
    reply.to_s.should start_with "Status: 200 OK\r\n"
  end

  it "answers a tournament that picks a saved robot with the 500 page, before the login check" do
    env = {"REQUEST_METHOD" => "GET", "PATH_INFO" => "/tournament", "QUERY_STRING" => "r=counter&w=mine",
           "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oj", "FOSSIL_USER" => "jkridner"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.failed("fossil sql: exit 1")
    cgi.serve
    reply.to_s.should start_with "Status: 500 Internal Server Error\r\n"
  end

  # Codex's second review (of 098596653c): stop at the failed read, and
  # check input where the route reads it, after its permission checks.
  it "stops a battle at the failed read instead of running the match" do
    env = {"REQUEST_METHOD" => "GET", "PATH_INFO" => "/battle", "SCRIPT_NAME" => "/ext/robots",
           "QUERY_STRING" => "r=counter&r=rabbit&w=mine&limit=1500&matches=2&seed=18446744073709551615",
           "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "jkridner"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.failed("fossil sql: exit 1")
    cgi.serve
    reply.to_s.should eq "Status: 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\n500 Internal Server Error: saved robots: fossil sql: exit 1\n"
  end

  it "checks input only where the route reads it, after the permission check" do
    run_cgi("o", "/version", "GET", "ignored=%FF").should start_with "Status: 200 OK"
    run_cgi("o", "/parse", "POST", "", "source=" + "x" * 70_000).should start_with "Status: 403 Forbidden"
    # Codex's third review: a field nobody reads may decode to invalid
    # UTF-8; only the robot source is checked decoded.
    run_cgi("oi", "/parse", "GET", "src=puts+1&ignored=%FF").should start_with "Status: 200 OK"
    run_cgi("oi", "/parse", "POST", "", "source=puts+1&ignored=%FF").should start_with "Status: 302"
    # Codex's fourth review: the decoded check sits where the parser would
    # see the source; a short POST still redirects, an oversized one still
    # gets the size-limit page, and the redirect's GET gets the 400.
    run_cgi("oi", "/parse", "POST", "", "source=%FF").should start_with "Status: 302"
    run_cgi("oi", "/parse", "POST", "", "source=" + "a" * 20_001 + "%FF").should start_with "Status: 200 OK"
    run_cgi("oi", "/parse", "GET", "src=%FF").should start_with "Status: 400 Bad Request"
    run_cgi("oi", "/parse", "POST", "", "source=" + "a" * 6_001 + "%FF").should start_with "Status: 400 Bad Request"
    run_cgi("oj", "/tournament", "GET", "r=counter&r=rabbit&r=rook&ignored=%FF").should start_with "Status: 403 Forbidden"
  end

  # Codex's review of 7d107f4a56: series seeds near UInt64::MAX raised.
  it "runs a series that ends at the top seed and refuses one that would pass it" do
    top = run_cgi("oi", "/battle", "GET", "r=counter&r=rabbit&matches=2&limit=15&seed=18446744073709551614")
    top.should start_with "Status: 200 OK"
    top.should contain "seeds 18446744073709551614 to 18446744073709551615"
    past = run_cgi("oi", "/battle", "GET", "r=counter&r=rabbit&matches=2&limit=15&seed=18446744073709551615")
    past.should start_with "Status: 200 OK"
    past.should contain "Seed 18446744073709551615 is too large for 2 matches"
  end
end

describe "the note that && and || now stop early" do
  it "is on the battle form, the tournament page and the static tournament page" do
    note = CrystalRobots::Web::CGI::SHORT_CUT_NOTE
    note.should contain("&&")
    run_cgi("oi", "/battle").should contain(note)
    run_cgi("oi", "/battle", "GET", "r=counter&r=rook&seed=3&limit=3000").should contain(note)
    run_cgi("oi", "/battle", "GET", "r=counter&r=rook&seed=3&limit=3000&matches=2").should contain(note)
    run_cgi("oi", "/tournament", "GET", "r=counter&r=rabbit&r=rook&seed=1&limit=30000").should contain(note)
    File.read(File.expand_path("../site/tournament/index.html", __DIR__)).should contain("may replay differently")
  end
end
