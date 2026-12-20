require "./spec_helper"
require "../src/web/cgi"
require "json"

# WikiRobots.from_host, the WebAssembly build's read of saved robots through
# its host's query call, run natively with a stand-in for the host: it pages
# `rows` ([name, artifact]) by name after args[0], HOST_PAGE at a time, as
# HOST_SQL does on a real host (it doesn't run the SQL).
private def host(rows : Array({String, String?}), calls : Array(Array(String))? = nil) : Proc(String, Array(String), String?)
  ->(sql : String, args : Array(String)) do
    calls << args if calls
    sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
    page = rows.select { |(name, _)| name > args[0] }.sort_by(&.[0]).first(CrystalRobots::Web::WikiRobots::HOST_PAGE)
    {"rows" => page.map { |(name, artifact)| [JSON::Any.new(name), JSON::Any.new(artifact)] }}.to_json.as(String?)
  end
end

# A wiki artifact as Fossil writes one: cards, the W card's byte count, the text.
private def artifact(name : String, text : String) : String
  "D 2026-12-20T00:00:00\nL #{name}\nU u\nW #{text.bytesize}\n#{text}\nZ 0123456789abcdef0123456789abcdef\n"
end

private def page(src : String) : String
  "A robot.\n\n```crystal\n#{src}\n```\n"
end

describe "CrystalRobots::Web::WikiRobots.from_host" do
  it "reads every saved robot, page after page, by name" do
    rows = (1..150).map { |k| {"robot/r#{k.to_s.rjust(3, '0')}", artifact("robot/r#{k}", page("# robot #{k}")).as(String?)} }
    calls = [] of Array(String)
    robots = CrystalRobots::Web::WikiRobots.from_host(host(rows, calls))
    robots.error.should be_nil
    robots.names.size.should eq(150)
    robots.pages["r150"].should contain("# robot 150")
    # three pages: 64, 64, then 22 (short, so the last)
    calls.should eq([[""], ["robot/r064"], ["robot/r128"]])
  end

  it "takes the W card's exact bytes, multibyte text included" do
    text = page("# é € 🤖 a robot") + "Trailing line\n"
    robots = CrystalRobots::Web::WikiRobots.from_host(host([{"robot/uni", artifact("robot/uni", text).as(String?)}]))
    robots.pages["uni"].should eq(text)
  end

  it "skips a phantom (no artifact), a deleted page (empty W), and names outside robot/" do
    rows = [
      {"robot/ghost", nil.as(String?)},
      {"robot/gone", artifact("robot/gone", "").as(String?)},
      {"robots-list", artifact("robots-list", page("x")).as(String?)},
      {"robot/kept", artifact("robot/kept", page("# kept")).as(String?)},
    ]
    CrystalRobots::Web::WikiRobots.from_host(host(rows)).pages.keys.should eq(["kept"])
  end

  it "keeps the first row of a name listed twice (a tie on the latest time, newest first)" do
    rows = [{"robot/twin", artifact("robot/twin", page("# newer")).as(String?)},
            {"robot/twin", artifact("robot/twin", page("# older")).as(String?)}]
    stub = ->(_sql : String, _args : Array(String)) { {"rows" => rows.map { |(n, a)| [n, a] }}.to_json.as(String?) }
    CrystalRobots::Web::WikiRobots.from_host(stub).pages["twin"].should contain("# newer")
  end

  it "reports each way the host's answer can fail, as the read's error" do
    {
      nil                                             => "the host gave no reply to the saved-robot query",
      "not json"                                      => "the host's reply to the saved-robot query isn't JSON",
      %({"error":"no such table: tag"})               => "the host refused the saved-robot query: no such table: tag",
      %({"error":{"code":"denied","message":"no j"}}) => "the host refused the saved-robot query: no j",
      %({"answer":[]})                                => "the host's reply to the saved-robot query has no rows",
      %({"rows":["robot/a"]})                         => "the host's saved-robot reply has a row that isn't a list",
      %({"rows":[[1,"x"]]})                           => "the host's saved-robot reply has a row with no name",
      %({"rows":[["robot/a",{"base64":"eA=="}]]})     => %(the host's saved-robot reply has robot/a's artifact as {"base64":"eA=="}, not text),
    }.each do |reply, message|
      robots = CrystalRobots::Web::WikiRobots.from_host(->(_sql : String, _args : Array(String)) { reply })
      {reply, robots.error}.should eq({reply, message})
      robots.names.should be_empty
    end
  end

  it "refuses a page whose names go back, rather than loop or miss robots" do
    stub = ->(_sql : String, _args : Array(String)) { %({"rows":[["robot/b","x"],["robot/a","x"]]}).as(String?) }
    CrystalRobots::Web::WikiRobots.from_host(stub).error.should eq(%(the host's saved-robot query listed "robot/a" after "robot/b", out of order))
  end

  it "stops after HOST_PAGES_MAX full pages, saying so" do
    stub = ->(_sql : String, args : Array(String)) do
      start = args[0].empty? ? 0 : args[0].lchop("robot/r").to_i + 1
      {"rows" => (start...start + 64).map { |k| ["robot/r#{k.to_s.rjust(6, '0')}", "x"] }}.to_json.as(String?)
    end
    CrystalRobots::Web::WikiRobots.from_host(stub).error.should eq("the saved-robot query needed more than 200 pages")
  end
end
