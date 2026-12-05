require "./spec_helper"
require "../src/battle/step_robot"
require "../src/battle/svg_replay"
require "../src/web/robot_api"
require "../src/browser"
require "../src/web/cgi"

{% if flag?(:crd_wasm32) %}
  private def wasm32_tournament(request : String) : JSON::Any
    file = File.tempfile("crd-wasm32-tournament", ".json")
    begin
      file.print(request)
      file.flush
      output = IO::Memory.new
      status = Process.run("node", ["spec/support/wasm32_tournament_check.mjs", "site/crystal-robots.wasm", file.path], output: output, error: STDERR)
      raise "tournament driver exited #{status.exit_code}" unless status.success?
      JSON.parse(output.to_s)
    ensure
      file.delete
    end
  end

  private def wasm32_ast(source : String) : JSON::Any
    file = File.tempfile("crd-wasm32-ast", ".cr")
    begin
      file.print(source)
      file.flush
      output = IO::Memory.new
      status = Process.run("node", ["spec/support/wasm32_ast_check.mjs", "site/crystal-robots.wasm", file.path], output: output, error: STDERR)
      raise "ast driver exited #{status.exit_code}" unless status.success?
      JSON.parse(output.to_s)
    ensure
      file.delete
    end
  end
{% end %}

# `site/crystal-robots.wasm` is the browser build of `src/browser.cr`
# (Phase 5b-1): the tokenizer/parser, checker and WASM emitter (`crd_run`)
# and the interpreter (`crd_interpret`, a separate call -- see the module
# comment in `src/browser.cr`) compiled with
# `crystal build --target wasm32-unknown-wasi` and linked against the
# wasm32-wasi-libs sysroot (libc, libgc, libpcre2). These specs run it
# through `spec/support/wasm32_check.mjs`, which drives it via the real
# `site/wasi-shim.js`, and check its report against the native compiler
# on the same source.
describe "Browser build (wasm32-unknown-wasi)" do
  wasm32_it "returns the same AST and parse error as the native export" do
    [File.read("examples/counter.cr"), "puts {{{"].each do |source|
      ptr = CrystalRobots::Browser.alloc(source.bytesize)
      ptr.copy_from(source.to_unsafe, source.bytesize)
      CrystalRobots::Browser.ast
      native = JSON.parse(String.new(Bytes.new(CrystalRobots::Browser.ast_result_ptr, CrystalRobots::Browser.ast_result_len)))
      wasm32_ast(source).should eq native
    end
  end

  wasm32_it "round-trips examples/test.cr identically to the native CLI" do
    source = File.read("examples/test.cr")
    report = Browser32.run(source)

    report["problems"].as_a.should be_empty
    report["interpreter"]["status"].as_s.should eq "finished after 4 steps"
    report["interpreter"]["puts"].as_s.should eq "19"

    program = C::Parser.new(source).program
    report["derivation"].as_s.should eq program.derivation

    native_wasm = C.compile_to_wasm(source)
    report["wasm_len"].as_i.should eq native_wasm.size
  end

  wasm32_it "matches the checker and derivation on every example robot" do
    Dir.glob("examples/*.cr").sort.each do |file|
      source = File.read(file)
      report = Browser32.run(source)
      report["trapped"]?.should be_nil

      program = C::Parser.new(source).program
      expected_problems = C::Checker.check(program).map(&.to_s)
      report["problems"].as_a.map(&.as_s).should eq expected_problems
      report["derivation"].as_s.should eq program.derivation
    end
  end

  wasm32_it "traps cleanly on a parse error, without affecting the next call" do
    # Crystal 1.18.2 has no working `rescue` on `wasm32`: a parse error
    # traps the whole module instead of reporting gracefully (see the
    # module comment in `src/browser.cr`); what it printed before
    # trapping still reaches stderr.
    report = Browser32.run("this is not valid crystal-robots syntax {{{")
    report["trapped"].as_bool.should be_true
    report["stderr"].as_s.should contain "Unexpected character"

    # Each `Browser32.run` is a fresh module instance, so a trap never
    # affects the next call.
    ok = Browser32.run("puts 1")
    ok["problems"].as_a.should be_empty
  end

  # Phase 5b-2: `crd_battle_run` (`src/browser.cr`) runs a whole match --
  # `Battle::Field#run_stepwise`, `src/battle/step_robot.cr`'s non-fiber,
  # non-raising engine -- inside one module instance, interleaving 2 to 4
  # robots the way `bin/crystal-robots`' own matches do, at the same
  # per-cycle granularity `field.cr`'s fiber-based `run` uses. `run` itself
  # is not the comparison target here: it depends on `spawn`/`Channel`,
  # untrusted on this build target (see `step_robot.cr`'s module comment),
  # so the ground truth is `run_stepwise` run natively -- the exact same
  # Crystal source `crd_battle_run` calls, compiled for the native target
  # instead of wasm32-unknown-wasi, the same cross-compilation-fidelity
  # comparison Phase 5b-1's own cases above make for `crd_run`/
  # `crd_interpret`. Same seed, same robots, same frame budget: standings,
  # frame count and the rendered SVG skeleton (Phase 6's `svg_skeleton`,
  # `src/battle/svg_replay.cr` -- the JS-driven in-page replay's static
  # shapes, `Battle.svg_animation`'s SMIL replay stays the served
  # `/battle` page's own renderer, untouched) must match exactly.
  # `spec/battle_spec.cr` and `spec/browser_spec.cr` cover the new
  # event-guaranteed frame log itself, natively, without needing the
  # compiled wasm32 module.
  wasm32_it "runs a battle identically to the native interpreter engine" do
    sniper = File.read("examples/sniper.cr").sub("range = scan(dir, 1) # look at a direction", "range = scan(dir, 1) # look at a direction\n      puts range")
    rabbit = File.read("examples/rabbit.cr")
    seed = 3_u64
    limit = 40_000_i64
    cps = 300
    max_frames = 500

    report = Browser32.battle([{"sniper", sniper}, {"rabbit", rabbit}], seed, limit, cps, max_frames)
    report["trapped"]?.should be_nil

    native = CrystalRobots::Battle::Field.new([{"sniper", sniper}, {"rabbit", rabbit}], seed: seed, limit: limit, max_frames: max_frames).run_stepwise
    report["winner"].as_s?.should eq native.winner.try(&.name)
    report["cycles"].as_i64.should eq native.cycles
    report["robots"].as_a.map { |r| {r["name"].as_s, r["active"].as_bool, r["damage"].as_i, r["restarts"].as_i} }.should eq(
      native.robots.map { |r| {r.name, r.active, r.damage, r.restarts} }
    )
    report["robots"][0]["output"].as_a.should_not be_empty
    report["robots"].as_a.map { |r| r["output"].as_a }.should eq(
      native.robots.map { |r| r.output.map_with_index { |line, i| JSON.parse({cycle: r.output_cycles[i], text: line}.to_json) } }
    )
    report["frame_count"].as_i.should eq native.frames.size
    report["robot_count"].as_i.should eq native.robots.size
    report["skeleton"].as_s.should eq CrystalRobots::Battle.svg_skeleton(native)
  end

  # A robot whose source fails to parse or check must not take the whole
  # match down with it: no `raise` on this target -- not even one rescued
  # in the very same function -- can be trusted not to trap the module
  # (Phase 5b-1's central finding, restated in `step_robot.cr`'s module
  # comment). It is reported inactive with its `error` instead, same as
  # `bin/crystal-robots`'s own matches and the served `/battle` page, and
  # the match still runs and picks a winner among the rest.
  wasm32_it "isolates a robot's parse error instead of trapping the whole match" do
    idle = File.read("examples/target.cr")
    report = Browser32.battle([{"bad", "if x\n"}, {"idle", idle}], 1_u64, 500_i64)
    report["trapped"]?.should be_nil

    bad_robot = report["robots"].as_a.find { |r| r["name"].as_s == "bad" }.not_nil!
    bad_robot["active"].as_bool.should be_false
    bad_robot["error"].as_s.should contain "Cannot reduce"
    report["winner"].as_s.should eq "idle"
  end

  wasm32_it "runs the same complete tournament report as native Browser.tournament_run" do
    robots = %w(sniper rook rabbit counter).map { |name| {name: name, source: File.read("examples/#{name}.cr")} }
    request = {robots: robots, seed: 3, limit: 3000}.to_json
    ptr = CrystalRobots::Browser.tournament_alloc(request.bytesize)
    ptr.copy_from(request.to_unsafe, request.bytesize)
    CrystalRobots::Browser.tournament_run
    native = JSON.parse(String.new(Bytes.new(CrystalRobots::Browser.tournament_result_ptr, CrystalRobots::Browser.tournament_result_len)))
    wasm = wasm32_tournament(request)
    wasm["trapped"]?.should be_nil
    wasm.should eq native
  end

  # Phase 6: `site/cheat-sheet.json` (`scripts/build_cheat_sheet.cr`, a
  # `ci.cr --with-wasm32` step) is the file the editor's page fetches; it
  # must be byte-identical to `RobotAPI.cheat_sheet_json` computed fresh
  # right now, not just structurally similar -- otherwise a rebuild that
  # changes `ENTRIES` without re-running the generator would ship a stale
  # cheat-sheet next to the always-current served panel.
  wasm32_it "exports site/cheat-sheet.json identical to the panel's own data, right now" do
    File.read("site/cheat-sheet.json").should eq CrystalRobots::Web::RobotAPI.cheat_sheet_json
  end

  # Phase 6: the editor forks an example, the kid edits it, and it must
  # still check clean through the same non-raising path (`crd_check`,
  # `Browser.check`) the live-typing loop uses -- proof that an edited
  # example round-trips through the module, not just an untouched one.
  wasm32_it "checks an edited example clean through crd_check, not just the untouched original" do
    original = File.read("examples/sniper.cr")
    edited = original.sub("main(\"Sniper\")", "main(\"Sniper Junior\")") + "# edited by the editor's live-check spec\n"
    edited.should_not eq original

    report = Browser32.check(edited)
    report["trapped"]?.should be_nil
    report["error"].raw.should be_nil
    report["problems"].as_a.should be_empty

    program = C::Parser.new(edited).program
    report["passes"].as_i.should eq program.passes
    report["derivation"].as_s.should eq program.derivation
  end

  # Crystal's allocator on wasm32 never frees, so a tournament's memory is
  # the sum of its fights' allocations. Codex's third review of the memory
  # slice found two that grew without bound: replay frames recorded for
  # fights that report only a winner (eight scanners at 100,000 cycles:
  # 176 MiB), and compiled mode parsing every robot twice per fight (eight
  # copies of a 400-assignment robot: trapped at 2.27 GiB). Both now stay
  # in single-digit MiB; the bound is the WASM host API's 128 MiB. The
  # scoped review found a third: each fight's new robots built their call
  # frames afresh (the deep-call case: 150 MiB, now 10 MiB with one pool),
  # and its second their task stacks (the pending-additions case: 146 MiB,
  # now 4.4 MiB).
  {"eight robots leaving 96 additions pending at each of 200 levels"               => {"def dive(n)\n  if n > 0\n    " + "1 + (" * 96 + "dive(n - 1)" + ")" * 96 + "\n  else\n    0\n  end\nend\nmain(\"p\") do\n  dive(199)\n  while true\n    sleep\n  end\nend\n", 30_000, "interpreter"},
   "eight robots calling 200 deep with 80 locals each"                             => {"def dive(n)\n" + (1..80).map { |k| "  a#{k} = #{k}\n" }.join + "  if n > 0\n    dive(n - 1)\n  end\n  0\nend\nmain(\"d\") do\n  dive(199)\n  while true\n    sleep\n  end\nend\n", 70_000, "interpreter"},
   "eight scanners at 100,000 cycles"                                              => {"main(\"s\") do\n  d = 0\n  while true\n    if scan(d, 10) == 0\n      d = (d + 20) % 360\n    end\n  end\nend\n", 100_000, "interpreter"},
   "eight compiled robots with 100 assignments each"                               => {"main(\"m\") do\n" + (1..100).map { |k| "  x#{k} = #{k}\n" }.join + "  while true\n    sleep\n  end\nend\n", 15, "compiled"},
   "eight large robots in compiled mode (too large to compile, so they fall back)" => {"main(\"b\") do\n" + (1..400).map { |k| "  x#{k} = #{k}\n" }.join + "  while true\n    sleep\n  end\nend\n", 15, "compiled"}}.each do |what, (source, limit, engine)|
    wasm32_it "runs a tournament of #{what} in under 128 MiB" do
      file = File.tempfile("crd-wasm32-tournament-memory", ".json")
      begin
        file.print({robots: (1..8).map { |k| {name: "r#{k}", source: source} }, seed: 1, limit: limit, engine: engine}.to_json)
        file.flush
        output = IO::Memory.new
        status = Process.run("node", ["spec/support/wasm32_tournament_memory.mjs", "site/crystal-robots.wasm", file.path], output: output, error: STDERR)
        status.success?.should be_true
        report = JSON.parse(output.to_s)
        report["trapped"].as_bool.should be_false
        report["fight_count"].as_i.should be > 100
        report["memory_bytes"].as_i64.should be < 128_i64 * 1024 * 1024
        report["engines"].as_a.uniq.should eq [engine == "compiled" && !what.includes?("fall back") ? "wasm" : "interpreter"]
      ensure
        file.delete
      end
    end
  end

  # Ticket 10bd39642c: the lexer copied the rest of the source for every
  # token, so parsing allocated quadratically, never freed on wasm32. A
  # tournament of eight different robots near the 20,000-character source
  # limit ended at 676 MiB; it now ends at about 16 MiB.
  wasm32_it "runs a tournament of eight different robots near the source limit in under 128 MiB" do
    robots = (1..8).map do |r|
      {name: "big#{r}", source: "main(\"b#{r}\") do\n" + (1..1250).map { |k| "  v#{r}x#{k} = #{k}\n" }.join + "  while true\n    sleep\n  end\nend\n"}
    end
    robots.max_of(&.[:source].size).should be < CrystalRobots::Web::CGI::SOURCE_LIMIT
    file = File.tempfile("crd-wasm32-distinct", ".json")
    begin
      file.print({robots: robots, seed: 1, limit: 15, engine: "interpreter"}.to_json)
      file.flush
      output = IO::Memory.new
      status = Process.run("node", ["spec/support/wasm32_tournament_memory.mjs", "site/crystal-robots.wasm", file.path], output: output, error: STDERR)
      status.success?.should be_true
      report = JSON.parse(output.to_s)
      report["trapped"].as_bool.should be_false
      report["fight_count"].as_i.should eq 153
      report["memory_bytes"].as_i64.should be < 128_i64 * 1024 * 1024
    ensure
      file.delete
    end
  end
end
