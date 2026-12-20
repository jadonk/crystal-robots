require "./spec_helper"
require "json"
require "../src/web/cgi"

# The stand-in host in spec/support/wasm32_cgi_check.mjs never runs HOST_SQL:
# it serves ready-made hex rows. This spec runs HOST_SQL itself, through
# `fossil sql` on a real repository, so a return to raw content() (which
# Stone sends as base64, and which once passed every other test) fails here.
# It needs fossil on PATH, and is pending where there is none.

private FOSSIL = Process.find_executable("fossil")

private def fossil!(home : String, args : Array(String), input : String? = nil) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(FOSSIL.not_nil!, args, input: input ? IO::Memory.new(input) : Process::Redirect::Close,
    output: output, error: error, env: {"HOME" => home}, chdir: home)
  raise "fossil #{args.first(2).join(' ')}: #{error}" unless status.success?
  output.to_s
end

# HOST_SQL as a host runs it: ?1 bound to the cursor, rows as JSON objects
# in column order, made into the host's {"rows": [[...]]} reply.
private def host_reply(home : String, repository : String, cursor : String) : String
  raise "cursor #{cursor.inspect} isn't hex" unless cursor.matches?(/\A[0-9A-F]*\z/)
  json = fossil!(home, ["sql", "--readonly", "-R", repository],
    ".mode json\n.param set ?1 \"'#{cursor}'\"\n#{CrystalRobots::Web::WikiRobots::HOST_SQL};\n")
  rows = json.strip.empty? ? [] of JSON::Any : JSON.parse(json).as_a
  {"rows" => rows.map { |row| row.as_h.values }}.to_json
end

describe "HOST_SQL run through fossil sql on a real repository" do
  it "gives every name and page as uppercase hex, which the app's host reader reads back" do
    pending!("no fossil on PATH") unless FOSSIL
    home = File.tempname("host-sql", nil)
    Dir.mkdir(home)
    begin
      repository = File.join(home, "robots.fossil")
      fossil!(home, ["init", repository])
      alpha = "An alpha robot, é.\n\n```crystal\n#{CrystalRobots::Web::EXAMPLES["target"]}\n```\n"
      File.write(File.join(home, "page.md"), alpha)
      fossil!(home, ["wiki", "create", "robot/alpha", "page.md", "-R", repository, "--mimetype", "text/x-markdown"])
      File.write(File.join(home, "page.md"), "beta, first\n")
      fossil!(home, ["wiki", "create", "robot/beta", "page.md", "-R", repository])
      File.write(File.join(home, "page.md"), "beta, newest\n")
      fossil!(home, ["wiki", "commit", "robot/beta", "page.md", "-R", repository])

      replies = [] of String
      call = ->(sql : String, args : Array(String)) do
        sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
        replies << host_reply(home, repository, args[0])
        replies.last.as(String?)
      end
      robots = CrystalRobots::Web::WikiRobots.from_host(call, log: IO::Memory.new)

      # The cells themselves: hex, never raw text or base64.
      rows = JSON.parse(replies.first)["rows"].as_a
      rows.size.should eq 2 # alpha, and beta at its newest: the query keeps each name's latest
      rows.each do |row|
        row[0].as_s.should match(/\A[0-9A-F]+\z/)
        row[1].as_s.should match(/\A[0-9A-F]+\z/)
      end
      String.new(rows.first[0].as_s.hexbytes).should eq("robot/alpha")

      # And what the app makes of them.
      robots.error.should be_nil
      robots.unreadable.should be_empty
      robots.pages.should eq({"alpha" => alpha, "beta" => "beta, newest\n"})
    ensure
      FileUtils.rm_rf(home)
    end
  end
end
