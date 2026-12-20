require "./spec_helper"
require "../src/web/cgi"
require "../src/battle/step_robot"

# `Field#run_stepwise` (src/battle/step_robot.cr, no fibers, no raise) runs
# matches on wasm32: the browser build and the CGI there. It must agree with
# `Field#run`, the native fiber path, on everything a page shows: winner,
# cycles, every recorded frame, and each robot's position, damage, error,
# restarts and output. Codex's review of 5173170a15 found two gaps, both
# covered here: top-level code that ran only once, and a literal and `tan`
# that raised.
private def parity_key(field : CrystalRobots::Battle::Field)
  {field.winner.try(&.name), field.cycles, field.frames.map(&.to_s),
   field.robots.map { |r| {r.name, r.x, r.y, r.damage, r.error, r.restarts, r.cycles, r.output, r.output_cycles} }}
end

private def both_paths(entries : Array({String, String}), seed : UInt64, limit : Int64)
  native = CrystalRobots::Battle::Field.new(entries, seed: seed, limit: limit, max_frames: 100).run
  stepwise = CrystalRobots::Battle::Field.new(entries, seed: seed, limit: limit, max_frames: 100).run_stepwise
  {parity_key(native), parity_key(stepwise)}
end

private def lone(body : String) : String
  "main(\"p\") do\n  #{body}\n  while true\n    sleep\n  end\nend\n"
end

describe "Field#run_stepwise against Field#run" do
  examples = CrystalRobots::Web::EXAMPLES

  it "agrees on every 2-, 3- and 4-robot group of the examples" do
    [2, 3, 4].each do |k|
      examples.keys.each_combination(k) do |group|
        [1_u64, 42_u64].each do |seed|
          native, stepwise = both_paths(group.map { |n| {n, examples[n]} }, seed, 20_000_i64)
          stepwise.should eq native
        end
      end
    end
  end

  it "reruns top-level code on every restart" do
    top_level = "drive(rand(360), 100)\n"
    [{"top", top_level}, {"test", examples["test"]}].each do |robot|
      native, stepwise = both_paths([robot, {"target", examples["target"]}], 1_u64, 3_000_i64)
      stepwise.should eq native
    end
  end

  it "fails a robot the same way for a literal outside Int32 and an overflowing tan" do
    ["puts 2147483648", "puts tan(90)", "puts tan(270)"].each do |body|
      native, stepwise = both_paths([{"p", lone(body)}, {"target", examples["target"]}], 1_u64, 600_i64)
      stepwise.should eq native
      native[3][0][4].should_not be_nil
    end
  end

  # Codex's second review (of 7d107f4a56): stacks left over from a failed
  # attempt (dive(200) reaches the call-depth limit only with a stale frame),
  # top-level order and the last `main`, compound assignment's operand
  # order and undefined left side, and the final error's wording.
  it "agrees on Codex's second-review probes" do
    dive = "def dive(n)\n  if n > 0\n    dive(n - 1)\n  else\n    7\n  end\nend\n"
    probes = {
      "leftover stacks" => dive + "global(a, dive(200))\nmain(\"p\") do\n  puts a\n  puts sqrt(\"oops\")\nend\n",
      "use before def"  => "puts later()\ndef later()\n  5\nend\n" + lone("puts 1"),
      "two mains"       => "main(\"a\") do\n  puts 1\nend\nmain(\"b\") do\n  puts 2\nend\n",
      "operand order"   => lone("x = 1\n  x += (x = 3)\n  puts x"),
      "undefined left"  => lone("if false\n    x = 1\n  end\n  x += 1\n  puts x"),
      "final error"     => lone("puts sqrt(\"oops\")"),
    }
    probes.each do |what, robot|
      native, stepwise = both_paths([{"p", robot}, {"target", examples["target"]}], 1_u64, 30_000_i64)
      {what, stepwise}.should eq({what, native})
    end
  end

  # Codex's review of 8162cf195c: the explicit machine unwinds `return`
  # and `break` through nested loops by markers; this exercises both
  # inside a call, with `until`, `case` on the call's result, and restarts.
  it "agrees on return and break through nested loops in a call" do
    robot = <<-ROBOT
      def find(n)
        i = 0
        while true
          j = 0
          until j > 3
            if i * j == n
              return i
            end
            j += 1
          end
          i += 1
          if i > 5
            break
          end
        end
        99
      end
      main("p") do
        x = 0
        while true
          case find(x)
          when 99
            puts 99
          when 0
            puts 0
          else
            puts x
          end
          x += 1
          if x > 30
            break
          end
        end
      end
      ROBOT
    native, stepwise = both_paths([{"p", robot}, {"target", examples["target"]}], 1_u64, 30_000_i64)
    stepwise.should eq native
    native[3][0][7].should_not be_empty # puts lines
    native[3][0][5].should be > 0       # restarts

    # `break` inside the inner loop must leave only that loop: the outer
    # one adds 10 each time round, so 4 x (2 + 10) = 48.
    walker = <<-ROBOT
      def walk()
        total = 0
        i = 0
        while i < 4
          j = 0
          until j > 5
            if j == 2
              break
            end
            total += 1
            j += 1
          end
          total += 10
          i += 1
        end
        total
      end
      main("p") do
        puts walk()
      end
      ROBOT
    native, stepwise = both_paths([{"p", walker}, {"target", examples["target"]}], 1_u64, 3_000_i64)
    stepwise.should eq native
    native[3][0][7].first.should eq "48"
  end

  # `replay: false` (tournament fights, series) must change nothing but the
  # recorded frames.
  it "gives the same outcome without replay frames, on both paths" do
    entries = [{"sniper", examples["sniper"]}, {"rook", examples["rook"]}]
    full = CrystalRobots::Battle::Field.new(entries, seed: 7_u64, limit: 20_000_i64, max_frames: 2).run
    [CrystalRobots::Battle::Field.new(entries, seed: 7_u64, limit: 20_000_i64, max_frames: 2, replay: false).run,
     CrystalRobots::Battle::Field.new(entries, seed: 7_u64, limit: 20_000_i64, max_frames: 2, replay: false).run_stepwise].each do |without|
      without.frames.should be_empty
      {without.winner.try(&.name), without.cycles, without.robots.map { |r| {r.x, r.y, r.damage, r.error, r.restarts} }}
        .should eq({full.winner.try(&.name), full.cycles, full.robots.map { |r| {r.x, r.y, r.damage, r.error, r.restarts} }})
    end
  end

  # Step robots share one parse (StepCode); Robot#program still gives each
  # caller its own tree, so changing it cannot touch other matches.
  it "gives each step robot its own program tree" do
    field = CrystalRobots::Battle::Field.new([{"a", examples["counter"]}, {"b", examples["counter"]}], limit: 300_i64).run_stepwise
    a = field.robots[0].program.not_nil!
    b = field.robots[1].program.not_nil!
    a.same?(b).should be_false
    a.derivation.should eq b.derivation

    # a robot the checker rejects still has its tree, and the tree is of
    # the source its match started with
    rejected = CrystalRobots::Battle::Field.new([{"r", "main(\"r\") do\n  puts missing\nend\n"}, {"b", examples["counter"]}], limit: 300_i64).run_stepwise.robots[0]
    rejected.error.should_not be_nil
    rejected.program.should_not be_nil
    robot = field.robots[0]
    before = robot.program.not_nil!.derivation
    robot.source = examples["target"]
    robot.program.not_nil!.derivation.should eq before
  end
end

describe "the step-by-step runner on ^" do
  it "evaluates both sides of ^ before using them, so the right side's effects come first" do
    source = "def hit(n)\n  puts n\n  n\nend\nmain(\"S\") do\n  puts \"bad\" ^ hit(3)\n  sleep\nend\n"
    field = CrystalRobots::Battle::Field.new([{"S", source}], seed: 1_u64)
    robot = field.robots.first
    robot.start_stepwise
    200.times do
      break if robot.error
      robot.step!
    end
    # hit ran (printed 3) before the string operand was refused
    robot.output.first.should eq "3"
    robot.error.should_not be_nil
  end
end
