require "spec"
require "../tools/try_it/blocks"

# The blog's "Try it" blocks as tools/try_it/try_it.cr reads them. This only
# parses; running the blocks takes hours and is try_it.cr's job, outside ci.cr.
describe "blog Try it blocks" do
  blocks = TryIt.parse(File.read(File.expand_path("../site/blog/index.html", __DIR__)))

  it "finds every block on the page" do
    page = File.read(File.expand_path("../site/blog/index.html", __DIR__))
    blocks.size.should be > 0
    blocks.size.should eq(page.scan(/<div class="tryit"/).size)
  end

  it "gives every block a commit, commands, shown output and well-formed marks" do
    problems = blocks.flat_map { |b| b.problems.map { |problem| "#{b.id} (line #{b.line_number}): #{problem}" } }
    problems.should be_empty, problems.join("\n")
  end

  it "reads vary marks, tolerances and cuts" do
    problems = [] of String
    lines = TryIt.parse_output(%(Finished in <span class="vary">1.06 seconds</span>\n...\ncompiled <span class="vary" data-tol="25%">200</span> ms; &lt;ok&gt;), problems)
    problems.should be_empty
    lines[1].cut?.should be_true
    lines[0].matches?("Finished in 420 microseconds").should be_true
    lines[0].matches?("Done in 1 second").should be_false
    lines[2].matches?("compiled 240 ms; <ok>").should be_true
    lines[2].matches?("compiled 260 ms; <ok>").should be_false
    lines[2].matches?("compiled fast ms; <ok>").should be_false
  end

  it "reports malformed marks" do
    problems = [] of String
    TryIt.parse_output(%(<span class="vary" data-tol="lots">3</span> <span class="vary" data-tol="1">abc</span> <b>x</b>), problems)
    problems.size.should eq(3)
  end

  it "names the shown line that differs and the real line beside it" do
    problems = [] of String
    shown = TryIt.parse_output("..\n\nFinished in <span class=\"vary\">1 seconds</span>\n2 examples, 0 failures, 0 errors, 0 pending", problems)
    real = ["HEAD is now at 9206c10", "..", "", "Finished in 2.2 seconds", "2 examples, 0 failures, 0 errors, 0 pending"]
    TryIt.compare(shown, real).should be_nil
    real[4] = "2 examples, 1 failures, 0 errors, 0 pending"
    TryIt.compare(shown, real).should eq(%(shown line 4: "2 examples, 0 failures, 0 errors, 0 pending"\n  real line 5: "2 examples, 1 failures, 0 errors, 0 pending"))
  end
end
