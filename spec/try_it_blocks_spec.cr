require "spec"
require "../tools/try_it/blocks"

# The blog's "Try it" blocks as tools/try_it/try_it.cr reads them. This only
# parses; running the blocks takes hours and is try_it.cr's job, outside ci.cr.

TRY_IT_SHA_A = "a" * 40
TRY_IT_SHA_B = "b" * 40

# A small page, independent of the blog: a nested div and an unindented
# </div> inside a block, a comment and a script holding tag-like text, and a
# block outside any commit section.
TRY_IT_FIXTURE = <<-HTML
  <section class="commit" id="c-one">
  <p class="commit-meta">Commit <a class="commit-link" href="https://github.com/x/y/commit/#{TRY_IT_SHA_A}">aaaaaaa</a></p>
    <div class="tryit">
      <div class="note">
  </div>
      <pre><code>echo one &amp;&amp; echo two</code></pre>
      <!-- <pre class="output"><code>not this</code></pre> -->
      <pre class="output"><code>one
    ...
  took <span class="vary">3</span> ms</code></pre>
    </div>
  </section>
  <script>const s = '<div class="tryit">';</script>
  <section class="commit" id="c-two">
  <p class="commit-meta">Commit <a class="commit-link" href="https://github.com/x/y/commit/#{TRY_IT_SHA_B}">bbbbbbb</a></p>
  <div class="tryit" data-needs="long" data-after="c-one" data-fails>
  <pre><code>false</code></pre>
  <pre class="output"><code>no</code></pre>
  </div>
  </section>
  <div class="tryit"><pre><code>x</code></pre><pre class="output"><code>y</code></pre></div>
  HTML

describe "blog Try it blocks" do
  page = File.read(File.expand_path("../site/blog/index.html", __DIR__))
  blocks = TryIt.parse(page)

  it "finds every block on the page" do
    blocks.size.should be > 0
    blocks.size.should eq(page.scan(/class="tryit"/).size)
  end

  it "gives every block a commit, commands, shown output and well-formed marks and chains" do
    problems = blocks.flat_map { |b| b.problems.map { |problem| "#{b.id} (line #{b.line_number}): #{problem}" } }
    problems += blocks.compact_map { |b| (chain = TryIt.chain(b, blocks)).is_a?(String) ? chain : nil }
    problems.should be_empty, problems.join("\n")
  end

  it "reads blocks by their element boundaries" do
    one, two, stray = TryIt.parse(TRY_IT_FIXTURE)
    one.id.should eq("c-one")
    one.commit.should eq(TRY_IT_SHA_A)
    one.commands.should eq("echo one && echo two")
    one.output.map(&.text).should eq(["one", "  ...", "took 3 ms"])
    one.output[1].cut?.should be_true
    one.problems.should be_empty
    two.commit.should eq(TRY_IT_SHA_B)
    two.needs.should eq(["long"])
    two.after.should eq("c-one")
    two.fails?.should be_true
    two.problems.should be_empty
    TryIt.chain(two, [one, two]).as(Array).map(&.id).should eq(["c-one", "c-two"])
    stray.problems.should contain("not inside a commit section")
  end

  it "rejects bad ids and chains that repeat" do
    page = TRY_IT_FIXTURE.sub(%(id="c-one"), %(id="C One"))
    TryIt.parse(page).first.problems.join.should contain("lowercase letters")
    one, two = TryIt.parse(TRY_IT_FIXTURE)
    looped = TryIt::Block.new("c-one", one.commit, [] of String, "c-two", false, [] of {String, String}, "x", one.output, 1, [] of String)
    TryIt.chain(two, [looped, two]).should eq("c-two appears twice in the chain of c-two")
  end

  it "reads file blocks and checks their names" do
    section = ->(files : String, commands_first : Bool) do
      commands = %(<pre><code>crystal run a.cr</code></pre>)
      body = commands_first ? commands + files : files + commands
      %(<section class="commit" id="c-f"><p class="commit-meta">Commit <a class="commit-link" href="https://github.com/x/y/commit/#{TRY_IT_SHA_A}">a</a></p>) +
      %(<div class="tryit">#{body}<pre class="output"><code>ok</code></pre></div></section>)
    end
    good = TryIt.parse(section.call(%(<pre class="file" data-file="a.cr"><code>puts 1 &lt; 2</code></pre>), false)).first
    good.problems.should be_empty
    good.files.should eq([{"a.cr", "puts 1 < 2"}])
    TryIt.parse(section.call(%(<pre class="file" data-file="../a.cr"><code>x</code></pre>), false)).first.problems.join.should contain("plain relative file name")
    TryIt.parse(section.call(%(<pre class="file" data-file="a.cr"><code>x</code></pre><pre class="file" data-file="a.cr"><code>y</code></pre>), false)).first.problems.should contain("file a.cr is shown twice")
    TryIt.parse(section.call(%(<pre class="file" data-file="a.cr"><code>x</code></pre>), true)).first.problems.should contain("file a.cr comes after the commands")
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

  it "takes numbers as plain digits or comma groups of three, and ignores trailing spaces on both sides" do
    problems = [] of String
    line = TryIt.parse_output(%(<span class="vary">12,345</span> bytes  ), problems).first
    line.matches?("1,234,567 bytes").should be_true
    line.matches?("1234567 bytes").should be_true
    line.matches?("1,,2 bytes").should be_false
    line.matches?("12,34 bytes").should be_false
    TryIt.number?("1,,2").should be_false
  end

  it "takes the commit link only from inside its commit-meta paragraph" do
    page = TRY_IT_FIXTURE.sub(%(<p class="commit-meta">Commit <a class="commit-link" href="https://github.com/x/y/commit/#{TRY_IT_SHA_A}">aaaaaaa</a></p>), %(<p class="commit-meta">Commit</p><a class="commit-link" href="https://github.com/x/y/commit/#{TRY_IT_SHA_A}">aaaaaaa</a>))
    TryIt.parse(page).first.problems.should contain("its section names no commit")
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

  it "fails output after the last shown line unless the excerpt ends with a cut" do
    problems = [] of String
    real = ["checkout chatter", "1", "0", "Unhandled exception"]
    TryIt.compare(TryIt.parse_output("1\n0", problems), real).should eq(%(the real output goes on after the last shown line (the excerpt doesn't end with ...)\n  real line 4: "Unhandled exception"))
    TryIt.compare(TryIt.parse_output("1\n0\n...", problems), real).should be_nil
  end
end
