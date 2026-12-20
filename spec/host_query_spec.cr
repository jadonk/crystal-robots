require "./spec_helper"
require "../src/web/cgi"
require "json"

# WikiRobots.from_host, the WebAssembly build's read of saved robots through
# its host's query call, run natively with a stand-in for the host: it pages
# `rows` by name after args[0], HOST_PAGE at a time, as HOST_SQL does on a
# real host (it doesn't run the SQL). Each row is name, artifact (nil when
# over HOST_ARTIFACT_MAX), artifact size. Error cases that must not trap on
# wasm32 are also run there (spec/wasm32_cgi_spec.cr).
private PAGE = CrystalRobots::Web::WikiRobots::HOST_PAGE
private MAX  = CrystalRobots::Web::WikiRobots::HOST_ARTIFACT_MAX

private alias Row = {String, String?, Int64}

private def row(name : String, artifact : String?, bytes : Int64? = nil) : Row
  {name, artifact, bytes || artifact.try(&.bytesize.to_i64) || (MAX + 1).to_i64}
end

private def host(rows : Array(Row), calls : Array(Array(String))? = nil) : Proc(String, Array(String), String?)
  ->(sql : String, args : Array(String)) do
    calls << args if calls
    sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
    # as the SQL orders them: by name, then newest first (the fixture's order)
    page = rows.each_with_index.select { |(r, _)| r[0] > args[0] }.to_a.sort_by { |(r, i)| {r[0], i} }.first(PAGE).map(&.[0])
    {"rows" => page.map { |(name, artifact, bytes)| [JSON::Any.new(name), JSON::Any.new(artifact), JSON::Any.new(bytes)] }}.to_json.as(String?)
  end
end

private def answer(reply : String?) : Proc(String, Array(String), String?)
  ->(_sql : String, _args : Array(String)) { reply.as(String?) }
end

# A wiki artifact as Fossil writes one: cards, the W card's byte count, the text.
private def artifact(name : String, text : String) : String
  "D 2026-12-20T00:00:00\nL #{name}\nU u\nW #{text.bytesize}\n#{text}\nZ 0123456789abcdef0123456789abcdef\n"
end

private def page(src : String) : String
  "A robot.\n\n```crystal\n#{src}\n```\n"
end

describe "CrystalRobots::Web::WikiRobots.from_host" do
  it "asks for exactly HOST_PAGE rows a page, and no text past HOST_ARTIFACT_MAX" do
    CrystalRobots::Web::WikiRobots::HOST_SQL.should end_with("LIMIT #{PAGE}")
    CrystalRobots::Web::WikiRobots::HOST_SQL.should contain("CASE WHEN b.size <= #{MAX} THEN content(b.uuid) END")
  end

  it "reads every saved robot, page after page, by name" do
    rows = (1..150).map { |k| row("robot/r#{k.to_s.rjust(3, '0')}", artifact("robot/r#{k}", page("# robot #{k}"))) }
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.names.size.should eq(150)
    robots.pages["r150"].should contain("# robot 150")
    expected = [[""]] + (1..(150 // PAGE)).map { |k| ["robot/r#{(k * PAGE).to_s.rjust(3, '0')}"] }
    calls.should eq(expected)
  end

  it "takes the W card's exact bytes, multibyte text included" do
    text = page("# é € 🤖 a robot") + "Trailing line\n"
    CrystalRobots::Web::WikiRobots.from_host(host([row("robot/uni", artifact("robot/uni", text))])).pages["uni"].should eq(text)
  end

  it "skips a deleted page and names outside robot/, and logs a page too large to read" do
    rows = [
      row("robot/big", nil, (MAX + 5).to_i64),
      row("robot/gone", artifact("robot/gone", "")),
      row("robots-list", artifact("robots-list", page("x"))),
      row("robot/kept", artifact("robot/kept", page("# kept"))),
    ]
    log = IO::Memory.new
    CrystalRobots::Web::WikiRobots.from_host(host(rows), log: log).pages.keys.should eq(["kept"])
    log.to_s.should eq("crystal-robots: saved robots: skipped robot/big (#{MAX + 5} bytes, over #{MAX})\n")
  end

  it "logs a page whose content the repository doesn't have, rather than drop it silently" do
    log = IO::Memory.new
    CrystalRobots::Web::WikiRobots.from_host(host([row("robot/lost", nil, 100_i64), row("robot/kept", artifact("robot/kept", page("# kept")))]), log: log).pages.keys.should eq(["kept"])
    log.to_s.should eq("crystal-robots: saved robots: skipped robot/lost (no content)\n")
  end

  it "takes a size given as text, as Stone gives every SQL cell" do
    text = page("# texty")
    a = artifact("robot/texty", text)
    stub = answer({"rows" => [["robot/texty", a, a.bytesize.to_s]]}.to_json)
    CrystalRobots::Web::WikiRobots.from_host(stub).pages["texty"].should eq(text)
  end
  it "settles a tie on the latest time as natively: the first live row, newest first" do
    newer_deleted = [row("robot/twin", artifact("robot/twin", "")), row("robot/twin", artifact("robot/twin", page("# live")))]
    CrystalRobots::Web::WikiRobots.from_host(host(newer_deleted)).pages["twin"].should contain("# live")
    hex = ->(a : String) { a.to_slice.hexstring }
    native = CrystalRobots::Web::WikiRobots.parse_rows("robot/twin #{hex.call(artifact("robot/twin", ""))}\nrobot/twin #{hex.call(artifact("robot/twin", page("# live")))}\n")
    native.as(Hash(String, String))["twin"].should contain("# live")
  end

  it "keeps a tie's live row when the deletion ends a full page and the live row starts the next" do
    rows = (1...PAGE).map { |k| row("robot/a#{k.to_s.rjust(2, '0')}", artifact("robot/a#{k}", page("# a#{k}"))) }
    rows << row("robot/twin", artifact("robot/twin", ""))
    rows << row("robot/twin", artifact("robot/twin", page("# live")))
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.pages["twin"].should contain("# live")
    # the second page starts again just before robot/twin
    calls[1].should eq(["robot/a#{(PAGE - 1).to_s.rjust(2, '0')}"])
  end

  it "refuses a full page that is all one name with no live row" do
    rows = (0..PAGE).map { row("robot/tie", artifact("robot/tie", "")) }
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows), log: IO::Memory.new)
    robots.error.should eq("more than #{PAGE} rows tie for robot/tie's latest version")
  end

  it "reports each way the host's answer can fail, as the read's error" do
    {
      nil                                                     => "the host gave no reply to the saved-robot query",
      "[]"                                                    => "the host's reply to the saved-robot query isn't a JSON object",
      %({"error":"no such table: tag"})                       => "the host refused the saved-robot query: no such table: tag",
      %({"error":{"code":"denied","message":"no j"}})         => "the host refused the saved-robot query: no j",
      %({"error":42})                                         => "the host refused the saved-robot query: 42",
      %({"answer":[]})                                        => "the host's reply to the saved-robot query has no rows",
      %({"rows":["robot/a"]})                                 => "the host's saved-robot reply has a row that isn't a list",
      %({"rows":[["robot/a","x"]]})                           => "the host's saved-robot reply has a row of 2 cells, not 3",
      %({"rows":[[1,"x",1]]})                                 => "the host's saved-robot reply has a row with no name",
      %({"rows":[["robot/a","x","big"]]})                     => %(the host's saved-robot reply has robot/a's size as "big", not a whole number),
      %({"rows":[["robot/a","D 1\\nW abc",9]]})               => "robot/a: its W card ends the artifact, with no text after it",
      %({"rows":[["robot/a","D 1\\nW",9]]})                   => "robot/a: its W card ends the artifact, with no text after it",
      %({"rows":[["robot/a","D 1\\nW\\nx",9]]})               => "robot/a: its W card has no size",
      %({"rows":[["robot/a","W -0\\nx\\n",9]]})               => "robot/a: its W card's size -0 isn't a size",
      %({"rows":[["robot/a","W +1\\nx\\n",9]]})               => "robot/a: its W card's size +1 isn't a size",
      %({"rows":[["robot/a","W 1\\né\\n",9]]})                => "robot/a: its text isn't valid UTF-8 (its W size may cut a character)",
      %({"rows":[["robot/a",{"base64":"eA=="},1]]})           => %(the host's saved-robot reply has robot/a's artifact as {"base64":"eA=="}, not text),
      %({"rows":[["robot/a","W 9999999999999999999\\nx",9]]}) => "robot/a: its W card's size 9999999999999999999 isn't a size",
      %({"rows":[["robot/a","W 2147483647\\nx",9]]})          => "robot/a: its W card says 2147483647 bytes, but 1 follow",
      %({"rows":[["robot/a","W abc\\nhello",9]]})             => "robot/a: its W card's size abc isn't a size",
      %({"rows":[["robot/a","W 99\\nabc",9]]})                => "robot/a: its W card says 99 bytes, but 3 follow",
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
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(%({"rows":[["robot/b","x",1],["robot/a","x",1]]})), log: IO::Memory.new)
    robots.error.should eq(%(the host's saved-robot query listed "robot/a" after "robot/b", out of order))
  end

  it "stops when the replies outgrow what one request can hold, saying so" do
    big = "x" * 100_000
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : args[0].lchop("robot/r").to_i + 1
      {"rows" => (start...start + PAGE).map { |k| a = artifact("robot/r#{k}", big); ["robot/r#{k.to_s.rjust(6, '0')}", a, a.bytesize] }}.to_json.as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query's replies passed #{CrystalRobots::Web::WikiRobots::HOST_BYTES_MAX // 1048576} MiB, more than one request can hold")
  end

  it "stops after HOST_PAGES_MAX full pages, saying so" do
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : args[0].lchop("robot/r").to_i + 1
      {"rows" => (start...start + PAGE).map { |k| a = artifact("robot/r#{k}", page("x")); ["robot/r#{k.to_s.rjust(6, '0')}", a, a.bytesize] }}.to_json.as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query needed more than #{CrystalRobots::Web::WikiRobots::HOST_PAGES_MAX} pages")
  end
end
