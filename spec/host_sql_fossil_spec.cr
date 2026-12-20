require "./spec_helper"
require "json"
require "../src/web/cgi"

# The stand-in host in spec/support/wasm32_cgi_check.mjs never runs HOST_SQL:
# it serves ready-made hex rows. This spec runs HOST_SQL itself, through
# `fossil sql` on a real repository, so a return to raw content() (which
# Stone sends as base64, and which once passed every other test) fails here.
# It needs fossil on PATH, and is pending where there is none. The gate's
# root installs Alpine's fossil 2.27 (tools/wasm-root/toolchain-reader-*.txt);
# any recent fossil gives the same answer to this query.

private FOSSIL = Process.find_executable("fossil")

private def fossil!(home : String, args : Array(String), input : String? = nil) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(FOSSIL.not_nil!, args, input: input ? IO::Memory.new(input) : Process::Redirect::Close,
    # Only what fossil needs: none of the caller's settings, homes or
    # identity, so the repository and its config stay in `home`.
    output: output, error: error, clear_env: true,
    env: {"HOME" => home, "PATH" => ENV["PATH"]? || "/usr/bin:/bin", "USER" => "spec"}, chdir: home)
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
  # Crystal prints a pending test's name but not pending!'s reason: so the
  # name carries it.
  it "gives every name and page as uppercase hex, which the app's host reader reads back#{FOSSIL ? "" : " (pending: no fossil on PATH)"}" do
    pending!("no fossil on PATH") unless FOSSIL
    home = File.tempname("host-sql", nil)
    Dir.mkdir(home)
    begin
      repository = File.join(home, "robots.fossil")
      fossil!(home, ["init", repository, "--admin-user", "spec"])
      alpha = "An alpha robot, é.\n\n```crystal\n#{CrystalRobots::Web::EXAMPLES["target"]}\n```\n"
      File.write(File.join(home, "page.md"), alpha)
      fossil!(home, ["wiki", "create", "robot/alpha", "page.md", "-R", repository, "--mimetype", "text/x-markdown"])
      File.write(File.join(home, "page.md"), "beta, first\n")
      fossil!(home, ["wiki", "create", "robot/beta", "page.md", "-R", repository])
      # Fossil dates a page's versions to the millisecond and has no option
      # to set one, so wait until the clock has passed the first version's
      # date: the two versions then always differ, and an older one coming
      # back can't hide behind a tie.
      first = fossil!(home, ["sql", "--readonly", "-R", repository,
                             "SELECT strftime('%Y-%m-%dT%H:%M:%f', max(x.mtime)) FROM tag t JOIN tagxref x ON x.tagid = t.tagid WHERE t.tagname = 'wiki-robot/beta'"]).strip.delete('\'')
      first.should match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}\z/)
      # A clock a second or more behind the first version's date is a fault to
      # report, not to wait out.
      deadline = Time.monotonic + 1.second
      until Time.utc.to_s("%Y-%m-%dT%H:%M:%S.%L") > first
        fail "the clock hasn't passed beta's first version, #{first}, after a second" if Time.monotonic > deadline
        sleep 1.millisecond
      end
      File.write(File.join(home, "page.md"), "beta, newest\n")
      fossil!(home, ["wiki", "commit", "robot/beta", "page.md", "-R", repository])
      # 18 more, so the 20 pages take two of the query's 16-row pages
      (1..18).each do |k|
        File.write(File.join(home, "page.md"), "r#{k}\n")
        fossil!(home, ["wiki", "create", "robot/r#{k.to_s.rjust(2, '0')}", "page.md", "-R", repository])
      end

      replies = [] of String
      cursors = [] of String
      call = ->(sql : String, args : Array(String)) do
        sql.should eq(CrystalRobots::Web::WikiRobots::HOST_SQL)
        cursors << args[0]
        replies << host_reply(home, repository, args[0])
        replies.last.as(String?)
      end
      robots = CrystalRobots::Web::WikiRobots.from_host(call, log: IO::Memory.new)

      # The cells themselves: hex, never raw text or base64.
      # Two of beta's versions can share a timestamp, and then both come
      # back (the reader takes the newer): so names are compared, not counts.
      rows = replies.flat_map { |reply| JSON.parse(reply)["rows"].as_a }
      rows.each do |row|
        row[0].as_s.should match(/\A[0-9A-F]+\z/)
        row[1].as_s.should match(/\A[0-9A-F]+\z/)
      end
      names = rows.map { |row| String.new(row[0].as_s.hexbytes) }.uniq
      names.should eq(["robot/alpha", "robot/beta"] + (1..18).map { |k| "robot/r#{k.to_s.rjust(2, '0')}" })

      # Only each page's newest version: every beta row returned carries the
      # latest date (D card) among beta's two versions, which differ.
      dated = ->(artifact : String) { artifact[/^D (\S+)$/m, 1] }
      every = JSON.parse(fossil!(home, ["sql", "--readonly", "-R", repository],
        ".mode json\nSELECT hex(content(b.uuid)) AS a FROM tag t JOIN tagxref x ON x.tagid = t.tagid JOIN blob b ON b.rid = x.rid WHERE t.tagname = 'wiki-robot/beta';\n")).as_a
      every.size.should eq 2
      dates = every.map { |row| dated.call(String.new(row["a"].as_s.hexbytes)) }
      dates.uniq.size.should eq 2
      newest = dates.max
      returned = rows.select { |row| String.new(row[0].as_s.hexbytes) == "robot/beta" }
      returned.should_not be_empty
      returned.each { |row| dated.call(String.new(row[1].as_s.hexbytes)).should eq(newest) }
      # Paging: the second query starts after the first page's last name, in hex.
      first = JSON.parse(replies.first)["rows"].as_a
      first.size.should eq CrystalRobots::Web::WikiRobots::HOST_PAGE
      cursors.size.should eq 2
      cursors.should eq(["", first.last[0].as_s])

      # And what the app makes of them.
      robots.error.should be_nil
      robots.unreadable.should be_empty
      robots.pages["alpha"].should eq(alpha)
      robots.pages["beta"].should eq("beta, newest\n")
      robots.pages.size.should eq 20
    ensure
      FileUtils.rm_rf(home)
    end
  end
end
