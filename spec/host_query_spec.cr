require "./spec_helper"
require "../src/web/cgi"
require "json"

# WikiRobots.from_host, the WebAssembly build's read of saved robots through
# its host's query call, run natively with a stand-in for the host: it pages
# `rows` ([name, artifact]) by name after args[0], HOST_PAGE at a time, as
# HOST_SQL does on a real host (it doesn't run the SQL). Error cases that
# must not trap on wasm32 are also run there (spec/wasm32_cgi_spec.cr).
private PAGE = CrystalRobots::Web::WikiRobots::HOST_PAGE

private def host(rows : Array({String, String?}), calls : Array(Array(String))? = nil) : Proc(String, Array(String), String?)
  ->(sql : String, args : Array(String)) do
    calls << args if calls
    sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
    page = rows.select { |(name, _)| name > args[0] }.sort_by(&.[0]).first(PAGE)
    {"rows" => page.map { |(name, artifact)| [JSON::Any.new(name), JSON::Any.new(artifact)] }}.to_json.as(String?)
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
  it "asks for exactly HOST_PAGE rows a page" do
    CrystalRobots::Web::WikiRobots::HOST_SQL.should end_with("LIMIT #{PAGE}")
  end

  it "reads every saved robot, page after page, by name" do
    rows = (1..150).map { |k| {"robot/r#{k.to_s.rjust(3, '0')}", artifact("robot/r#{k}", page("# robot #{k}")).as(String?)} }
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.names.size.should eq(150)
    robots.pages["r150"].should contain("# robot 150")
    # full pages, then a short one: each asks from the last name read
    expected = [[""]] + (1..(150 // PAGE)).map { |k| ["robot/r#{(k * PAGE).to_s.rjust(3, '0')}"] }
    calls.should eq(expected)
  end

  it "takes the W card's exact bytes, multibyte text included" do
    text = page("# é € 🤖 a robot") + "Trailing line\n"
    robots = CrystalRobots::Web::WikiRobots.from_host(host([{"robot/uni", artifact("robot/uni", text).as(String?)}]))
    robots.pages["uni"].should eq(text)
  end

  it "skips a phantom (null artifact), a deleted page (empty W), and names outside robot/" do
    rows = [
      {"robot/ghost", nil.as(String?)},
      {"robot/gone", artifact("robot/gone", "").as(String?)},
      {"robots-list", artifact("robots-list", page("x")).as(String?)},
      {"robot/kept", artifact("robot/kept", page("# kept")).as(String?)},
    ]
    CrystalRobots::Web::WikiRobots.from_host(host(rows)).pages.keys.should eq(["kept"])
  end

  it "settles a tie on the latest time as natively: the first live row, newest first" do
    newer_live = [["robot/twin", artifact("robot/twin", page("# newer"))], ["robot/twin", artifact("robot/twin", page("# older"))]]
    CrystalRobots::Web::WikiRobots.from_host(answer({"rows" => newer_live}.to_json)).pages["twin"].should contain("# newer")
    newer_deleted = [["robot/twin", artifact("robot/twin", "")], ["robot/twin", artifact("robot/twin", page("# live"))]]
    CrystalRobots::Web::WikiRobots.from_host(answer({"rows" => newer_deleted}.to_json)).pages["twin"].should contain("# live")
    # the native read, given the same two artifacts in the same order
    hex = ->(a : String) { a.to_slice.hexstring }
    native = CrystalRobots::Web::WikiRobots.parse_rows("robot/twin #{hex.call(artifact("robot/twin", ""))}\nrobot/twin #{hex.call(artifact("robot/twin", page("# live")))}\n")
    native.as(Hash(String, String))["twin"].should contain("# live")
  end

  it "reports each way the host's answer can fail, as the read's error" do
    {
      nil                                                   => "the host gave no reply to the saved-robot query",
      "[]"                                                  => "the host's reply to the saved-robot query isn't a JSON object",
      %({"error":"no such table: tag"})                     => "the host refused the saved-robot query: no such table: tag",
      %({"error":{"code":"denied","message":"no j"}})       => "the host refused the saved-robot query: no j",
      %({"error":42})                                       => "the host refused the saved-robot query: 42",
      %({"answer":[]})                                      => "the host's reply to the saved-robot query has no rows",
      %({"rows":["robot/a"]})                               => "the host's saved-robot reply has a row that isn't a list",
      %({"rows":[["robot/a"]]})                             => "the host's saved-robot reply has a row of 1 cells, not 2",
      %({"rows":[[1,"x"]]})                                 => "the host's saved-robot reply has a row with no name",
      %({"rows":[["robot/a",{"base64":"eA=="}]]})           => %(the host's saved-robot reply has robot/a's artifact as {"base64":"eA=="}, not text),
      %({"rows":[["robot/a","W 9999999999999999999\\nx"]]}) => "robot/a: its W card's size 9999999999999999999 isn't a size",
      %({"rows":[["robot/a","W 99\\nabc"]]})                => "robot/a: its W card says 99 bytes, but 3 follow",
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
    robots = CrystalRobots::Web::WikiRobots.from_host(answer(%({"rows":[["robot/b","x"],["robot/a","x"]]})), log: IO::Memory.new)
    robots.error.should eq(%(the host's saved-robot query listed "robot/a" after "robot/b", out of order))
  end

  it "stops when the replies outgrow what one request can hold, saying so" do
    big = "x" * 1_000_000
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : args[0].lchop("robot/r").to_i + 1
      {"rows" => (start...start + PAGE).map { |k| ["robot/r#{k.to_s.rjust(6, '0')}", artifact("robot/r#{k}", big)] }}.to_json.as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query's replies passed 16 MiB, more than one request can hold")
  end

  it "stops after HOST_PAGES_MAX full pages, saying so" do
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : args[0].lchop("robot/r").to_i + 1
      {"rows" => (start...start + PAGE).map { |k| ["robot/r#{k.to_s.rjust(6, '0')}", nil] }}.to_json.as(String?)
    end
    robots = CrystalRobots::Web::WikiRobots.from_host(stub, log: IO::Memory.new)
    robots.error.should eq("the saved-robot query needed more than 200 pages")
  end
end
