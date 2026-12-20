require "./spec_helper"
require "../src/web/cgi"
require "json"

# WikiRobots.from_host, the WebAssembly build's read of saved robots through
# its host's query call, run natively with a stand-in for the host: it pages
# `rows` by name after args[0], HOST_PAGE at a time, as HOST_SQL does on a
# real host (it doesn't run the SQL). Each row is sent as the host sends
# HOST_SQL's columns: hex of the name, hex of the artifact (null when over
# HOST_ARTIFACT_MAX or without content) and the artifact's size. Error cases
# that must not trap on wasm32 are also run there (spec/wasm32_cgi_spec.cr).
private PAGE = CrystalRobots::Web::WikiRobots::HOST_PAGE
private MAX  = CrystalRobots::Web::WikiRobots::HOST_ARTIFACT_MAX

private alias Row = {String, String?, Int64}

private def row(name : String, artifact : String?, bytes : Int64? = nil) : Row
  {name, artifact, bytes || artifact.try(&.bytesize.to_i64) || (MAX + 1).to_i64}
end

private def hex(text : String) : String
  text.to_slice.hexstring.upcase
end

# A row as HOST_SQL's columns come back: name and artifact in hex.
private def wire(r : Row) : Array(JSON::Any)
  name, artifact, bytes = r
  [JSON::Any.new(hex(name)), JSON::Any.new(artifact.try { |a| hex(a) }), JSON::Any.new(bytes)]
end

private def host(rows : Array(Row), calls : Array(Array(String))? = nil) : Proc(String, Array(String), String?)
  ->(sql : String, args : Array(String)) do
    calls << args if calls
    sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
    # as the SQL orders them: by name, then newest first (the fixture's order)
    # HOST_SQL compares hex(name) with the hex cursor; uppercase hex keeps the bytes' order
    page = rows.each_with_index.select { |(r, _)| hex(r[0]) > args[0] }.to_a.sort_by { |(r, i)| {r[0], i} }.first(PAGE).map(&.[0])
    {"rows" => page.map { |r| wire(r) }}.to_json.as(String?)
  end
end

private def answer(reply : String?) : Proc(String, Array(String), String?)
  ->(_sql : String, _args : Array(String)) { reply.as(String?) }
end

private def rows_reply(rows : Array(Array(JSON::Any))) : String
  {"rows" => rows}.to_json
end

# A wiki artifact as Fossil writes one: cards, the W card's byte count, the text.
private def artifact(name : String, text : String) : String
  "D 2026-12-20T00:00:00\nL #{name}\nU u\nW #{text.bytesize}\n#{text}\nZ 0123456789abcdef0123456789abcdef\n"
end

private def page(src : String) : String
  "A robot.\n\n```crystal\n#{src}\n```\n"
end

describe "CrystalRobots::Web::WikiRobots.from_host" do
  it "asks for names and artifacts in hex, HOST_PAGE rows a page, no text past HOST_ARTIFACT_MAX" do
    sql = CrystalRobots::Web::WikiRobots::HOST_SQL
    sql.should start_with("SELECT hex(substr(t.tagname, 6)) AS name_hex, ")
    sql.should contain("CASE WHEN b.size <= #{MAX} THEN hex(content(b.uuid)) END")
    sql.should contain("ORDER BY substr(t.tagname, 6), b.rid DESC")
    sql.should contain("AND hex(substr(t.tagname, 6)) > ?1 ")
    sql.should end_with("LIMIT #{PAGE}")
  end

  it "reads every saved robot, page after page, by name" do
    rows = (1..150).map { |k| row("robot/r#{k.to_s.rjust(3, '0')}", artifact("robot/r#{k}", page("# robot #{k}"))) }
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.unreadable.should be_empty
    robots.names.size.should eq(150)
    robots.pages["r150"].should contain("# robot 150")
    expected = [[""]] + (1..(150 // PAGE)).map { |k| [hex("robot/r#{(k * PAGE).to_s.rjust(3, '0')}")] }
    calls.should eq(expected)
  end

  it "takes the W card's exact bytes, multibyte text included" do
    text = page("# é € 🤖 a robot") + "Trailing line\n"
    CrystalRobots::Web::WikiRobots.from_host(host([row("robot/uni", artifact("robot/uni", text))])).pages["uni"].should eq(text)
  end

  it "skips a deleted page and names outside robot/, logs a page too large to read, and counts one the repository has lost" do
    rows = [
      row("robot/big", nil, (MAX + 5).to_i64),
      row("robot/gone", artifact("robot/gone", "")),
      row("robot/lost", "", 100_i64), # hex(NULL) is '' in SQLite
      row("robots-list", artifact("robots-list", page("x"))),
      row("robot/kept", artifact("robot/kept", page("# kept"))),
    ]
    log = IO::Memory.new
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows), log: log)
    robots.pages.keys.should eq(["kept"])
    robots.unreadable.should eq(["robot/lost (the repository has no copy of it)"])
    log.to_s.lines.first.should eq("crystal-robots: saved robots: skipped robot/big (#{MAX + 5} bytes, over #{MAX})")
  end

  it "settles a tie on the latest time as natively: the first live row, newest first" do
    newer_deleted = [row("robot/twin", artifact("robot/twin", "")), row("robot/twin", artifact("robot/twin", page("# live")))]
    CrystalRobots::Web::WikiRobots.from_host(host(newer_deleted)).pages["twin"].should contain("# live")
    native, _ = CrystalRobots::Web::WikiRobots.parse_rows("robot/twin #{hex(artifact("robot/twin", ""))}\nrobot/twin #{hex(artifact("robot/twin", page("# live")))}\n")
    native["twin"].should contain("# live")
  end

  it "keeps a tie's live row when the deletion ends a full page and the live row starts the next" do
    rows = (1...PAGE).map { |k| row("robot/a#{k.to_s.rjust(2, '0')}", artifact("robot/a#{k}", page("# a#{k}"))) }
    rows << row("robot/twin", artifact("robot/twin", ""))
    rows << row("robot/twin", artifact("robot/twin", page("# live")))
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.pages["twin"].should contain("# live")
    calls[1].should eq([hex("robot/a#{(PAGE - 1).to_s.rjust(2, '0')}")])
  end

  it "pages on past a name that isn't UTF-8 ending a full page, by its hex" do
    rows = (1...PAGE).map { |k| row("robot/a#{k.to_s.rjust(2, '0')}", artifact("robot/a#{k}", page("# a#{k}"))) }
    rows << row("robot/b\xFF", artifact("robot/b", page("# b")))
    rows << row("robot/c", artifact("robot/c", page("# c")))
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls), log: IO::Memory.new)
    robots.error.should be_nil
    robots.pages.keys.should contain("c")
    robots.unreadable.should eq(["robot/b\uFFFD (its name isn't UTF-8)"])
    calls[1].should eq([hex("robot/b\xFF")])
    calls[1][0].ascii_only?.should be_true
  end

  it "counts an artifact that comes back shorter than its size, and doesn't read an older row" do
    short = "W 0\n\n"
    rows = [row("robot/a", short, 100_i64), row("robot/a", artifact("robot/a", page("# older"))), row("robot/b", artifact("robot/b", page("# b")))]
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows), log: IO::Memory.new)
    robots.pages.keys.should eq(["b"])
    robots.unreadable.should eq(["robot/a (its artifact came back as 5 bytes, not its 100)"])
  end
  it "doesn't read an older row of a name whose newest row was skipped" do
    rows = [row("robot/a", nil, (MAX + 1).to_i64), row("robot/a", artifact("robot/a", page("# older"))), row("robot/b", artifact("robot/b", page("# b")))]
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows), log: IO::Memory.new)
    robots.pages.keys.should eq(["b"])
  end
  it "refuses a full page that is all one name with no live row" do
    rows = (0..PAGE).map { row("robot/tie", artifact("robot/tie", "")) }
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows), log: IO::Memory.new)
    robots.error.should eq("can't page past robot/tie: a whole page of its rows has no live version")
  end

  # A page that came back but can't be read is counted and named, on the
  # page and in the log; the robots around it still load, and its older rows
  # aren't used in its place.
  it "counts and names each page it couldn't read, and reads the rest" do
    good = artifact("robot/good", page("# good"))
    cases = {
      "W 2147483647\nx"                           => "its W card says 2147483647 bytes, but 1 follow",
      "W 9999999999999999999\nx"                  => "its W card's size 9999999999999999999 isn't a size",
      "W abc\nhello"                              => "its W card's size abc isn't a size",
      "W -0\nx\n"                                 => "its W card's size -0 isn't a size",
      "D 1\nW abc"                                => "its W card ends the artifact, with no text after it",
      "D 1\nW\nx"                                 => "its W card has no size",
      "W 99\nabc"                                 => "its W card says 99 bytes, but 3 follow",
      "D 1\nL robot/a\nZ 0\n"                     => "it has no W card",
      "W 1\n\xC3\n"                               => "its artifact isn't valid UTF-8",
      "W 1\né\n"                                  => "its W card says 1 bytes, but its text doesn't end there",
      "W 2\nhello\nZ abc\n"                       => "its W card says 2 bytes, but its text doesn't end there",
      "W 0\nhello\nZ abc\n"                       => "its W card says 0 bytes, but its text doesn't end there",
      "W 0\n\nhello\nZ abc\n"                     => "its W card says 0 bytes, but its text doesn't end there",
      "W 0\n\nZ still page text\nmore\nZ abc\n"   => "its W card says 0 bytes, but its text doesn't end there",
      "W 2\nhi\nZ still page text\nmore\nZ abc\n" => "its W card says 2 bytes, but its text doesn't end there",
      ""                                          => "it has no W card",
      "W 3\nabc\ndef\nZ abc\n"                    => "its W card says 3 bytes, but its text doesn't end there",
      "W 0\n\nZ a\n"                              => "its W card says 0 bytes, but its text doesn't end there",
      "W 2\nhi\nZ a\n"                            => "its W card says 2 bytes, but its text doesn't end there",
    }
    cases.each do |bad, why|
      rows = [wire(row("robot/a", bad)), wire(row("robot/a", artifact("robot/a", page("# older")))), wire(row("robot/good", good))]
      log = IO::Memory.new
      robots = CrystalRobots::Web::WikiRobots.from_host(answer(rows_reply(rows)), log: log)
      {bad, robots.error}.should eq({bad, nil})
      {bad, robots.names}.should eq({bad, ["good"]})
      {bad, robots.unreadable}.should eq({bad, ["robot/a (#{why})"]})
      {bad, robots.unreadable_note}.should eq({bad, "1 saved robot page couldn't be read: robot/a (#{why})."})
      {bad, log.to_s}.should eq({bad, "crystal-robots: saved robots: couldn't read robot/a (#{why})\n"})
    end
  end

  it "counts a page whose artifact isn't hex, or whose name isn't UTF-8" do
    rows = [
      [JSON::Any.new(hex("robot/b")), JSON::Any.new("not hex"), JSON::Any.new(5_i64)],
      [JSON::Any.new("726F626F742FFF"), JSON::Any.new(hex(artifact("x", page("x")))), JSON::Any.new(5_i64)],
    ]
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(rows_reply(rows)), log: IO::Memory.new)
    robots.error.should be_nil
    robots.unreadable.should eq(["robot/b (its artifact came back as text that isn't hex)", "robot/� (its name isn't UTF-8)"])
    robots.unreadable_note.should eq("2 saved robot pages couldn't be read: robot/b (its artifact came back as text that isn't hex); robot/� (its name isn't UTF-8).")
  end

  it "takes a size given as text, as Stone gives every SQL cell" do
    a = artifact("robot/texty", page("# texty"))
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(rows_reply([[JSON::Any.new(hex("robot/texty")), JSON::Any.new(hex(a)), JSON::Any.new(a.bytesize.to_s)]])))
    robots.pages["texty"].should eq(page("# texty"))
  end

  it "fails the whole read on a reply it can't use, saying why" do
    {
      nil                                                  => "the host gave no reply to the saved-robot query",
      "[]"                                                 => "the host's reply to the saved-robot query isn't a JSON object",
      %({"error":"no such table: tag"})                    => "the host refused the saved-robot query: no such table: tag",
      %({"error":{"code":"denied","message":"no j"}})      => "the host refused the saved-robot query: no j",
      %({"error":42})                                      => "the host refused the saved-robot query: 42",
      %({"answer":[]})                                     => "the host's reply to the saved-robot query has no rows",
      %({"rows":["x"]})                                    => "the host's saved-robot reply has a row that isn't a list",
      %({"rows":[["726F626F742F61","x"]]})                 => "the host's saved-robot reply has a row of 2 cells, not 3",
      %({"rows":[[1,"x",1]]})                              => "the host's saved-robot reply has a row with no name",
      %({"rows":[["zz","x",1]]})                           => %(the host's saved-robot reply has a name that isn't hex: "zz"),
      %({"rows":[["726F626F742F61","x","big"]]})           => %(the host's saved-robot reply has robot/a's size as "big", not a whole number),
      %({"rows":[["726F626F742F61",{"base64":"eA=="},1]]}) => %(the host's saved-robot reply has robot/a's artifact as {"base64":"eA=="}, not hex text),
    }.each do |reply, message|
      robots = CrystalRobots::Web::WikiRobots.from_host(answer(reply), log: IO::Memory.new)
      {reply, robots.error}.should eq({reply, message})
      robots.names.should be_empty
    end
  end

  it "shows the host's refusal with the repository's path taken out, and logs it whole" do
    log = IO::Memory.new
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(%({"error":"unable to open /srv/repos/robots.fossil"})), "/srv/repos/robots.fossil", log)
    robots.error.should eq("the host refused the saved-robot query: unable to open <repository>")
    log.to_s.should eq("crystal-robots: saved robots: the host refused the saved-robot query: unable to open /srv/repos/robots.fossil\n")
  end

  it "refuses a page whose names go back, rather than loop or miss robots" do
    rows = [wire(row("robot/b", "x")), wire(row("robot/a", "x"))]
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(rows_reply(rows)), log: IO::Memory.new)
    robots.error.should eq(%(the host's saved-robot query listed "robot/a" after "robot/b", out of order))
  end

  it "stops when the replies outgrow what one request can hold, saying so" do
    big = "x" * 100_000
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : String.new(args[0].hexbytes).lchop("robot/r").to_i + 1
      rows_reply((start...start + PAGE).map { |k| wire(row("robot/r#{k.to_s.rjust(6, '0')}", artifact("robot/r#{k}", big))) }).as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query's replies passed #{CrystalRobots::Web::WikiRobots::HOST_BYTES_MAX // 1048576} MiB, more than one request can hold")
  end

  it "stops after HOST_PAGES_MAX full pages, saying so" do
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : String.new(args[0].hexbytes).lchop("robot/r").to_i + 1
      rows_reply((start...start + PAGE).map { |k| wire(row("robot/r#{k.to_s.rjust(6, '0')}", artifact("robot/r#{k}", page("x")))) }).as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query needed more than #{CrystalRobots::Web::WikiRobots::HOST_PAGES_MAX} pages")
  end
end

describe "CrystalRobots::Web::WikiRobots.parse_rows (the native read)" do
  it "counts an empty artifact and a name that isn't UTF-8, and doesn't use their older rows" do
    pages, unreadable = CrystalRobots::Web::WikiRobots.parse_rows(
      "robot/a \n" \
      "robot/a #{hex(artifact("robot/a", page("# older")))}\n" \
      "robot/b\xFF #{hex(artifact("robot/b", page("# b")))}\n" \
      "robot/good #{hex(artifact("robot/good", page("# good")))}\n")
    pages.keys.should eq(["good"])
    unreadable.should eq(["robot/a (it has no W card)", "robot/b\uFFFD (its name isn't UTF-8)"])
  end

  it "shows the note on the overview with Markdown in it escaped" do
    env = {"PATH_INFO" => "/", "SCRIPT_NAME" => "/ext/robots", "FOSSIL_CAPABILITIES" => "oij", "FOSSIL_USER" => "u"}
    reply = IO::Memory.new
    cgi = CrystalRobots::Web::CGI.new(env, reply)
    cgi.wiki = CrystalRobots::Web::WikiRobots.new({} of String => String, unreadable: ["robot/a (its W card's size [x](http://example.org) isn't a size)"])
    cgi.serve
    reply.to_s.should contain("1 saved robot page couldn&#39;t be read: robot/a (its W card&#39;s size &#91;x&#93;(http://example.org) isn&#39;t a size).")
    reply.to_s.should_not contain("[x](http://example.org)")
    reply.to_s.should contain("None could be read.")
    reply.to_s.should_not contain("None yet.")
  end
  it "counts a page it couldn't read, as from_host does, and doesn't use its older rows" do
    pages, unreadable = CrystalRobots::Web::WikiRobots.parse_rows("robot/a #{hex("W 99\nabc")}\nrobot/a #{hex(artifact("robot/a", page("# older")))}\nrobot/good #{hex(artifact("robot/good", page("# good")))}\n")
    pages.keys.should eq(["good"])
    unreadable.should eq(["robot/a (its W card says 99 bytes, but 3 follow)"])
  end
end
