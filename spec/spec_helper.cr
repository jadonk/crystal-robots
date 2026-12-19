require "spec"

# The browser the headless specs use: the one ci.cr's --chromium wrote to
# spec/support/chromium.txt for its spec run, found as a path or on PATH
# (nil, so the specs are pending, when it can't be, as with /nonexistent);
# else the first of chromium, chromium-browser, google-chrome and
# google-chrome-stable on PATH. It is a file, not a spec option, because
# Crystal's spec runner parses its options at `require "spec"`, before a
# helper could add one. ci.cr deletes the file before and after its run; a
# copy left by a killed run is announced on STDERR, once, so it isn't silent.
SPEC_CHROMIUM = begin
  choice = File.join(__DIR__, "support", "chromium.txt")
  if File.exists?(choice)
    named = File.read(choice).strip
    found = Process.find_executable(named)
    STDERR.puts "browser: #{found || "#{named} (not found)"}, from spec/support/chromium.txt (written by ci.cr --chromium; delete it to use the PATH lookup)"
    found
  else
    %w[chromium chromium-browser google-chrome google-chrome-stable].compact_map { |name| Process.find_executable(name) }.first?
  end
end

def spec_chromium : String?
  SPEC_CHROMIUM
end

require "../src/crystal-robots"
require "semantic_version"
require "json"
require "base64"

alias C = CrystalRobots::Compiler

# Specs that execute emitted WebAssembly run it under node
# (spec/support/wasm_bridge.mjs), with every import answered here, by the
# same `Compiler::Host` the interpreter uses. They are the evidence that a
# compiled robot fights as an interpreted one does, so they always run:
# without node they fail rather than go pending. (They used wasmer through
# the wasmer shard until Dec 2026; no gate passed -Dwasmer, so for a while
# nothing ran them. node is already in every gate for the wasm32 specs.)
class WASMSpec
  BRIDGE = "spec/support/wasm_bridge.mjs"

  getter last_puts : String
  getter puts_out = [] of String
  getter host : CrystalRobots::Compiler::Host
  getter ticks = 0_i64

  def initialize(@last_puts = "", @host = CrystalRobots::Compiler::NullHost.new)
  end

  # One module running in its own node process, driven over its pipes.
  class Instance
    record Function, instance : Instance, name : String do
      def call(*args) : Int32?
        instance.call(name, args.to_a)
      end
    end

    record Global, instance : Instance, name : String do
      def value : Int32
        instance.global_value(name)
      end
    end

    @functions : Array(String)
    @globals : Array(String)
    @memories : Array(String)
    @process : Process

    def initialize(@spec : WASMSpec, wasm : Bytes)
      node = Process.find_executable("node") || raise "WASMSpec needs node on PATH (it runs #{BRIDGE})"
      @process = Process.new(node, [BRIDGE], input: :pipe, output: :pipe, error: :inherit)
      send({op: "load", wasm: Base64.strict_encode(wasm)})
      loaded = receive
      @functions = loaded["functions"].as_a.map(&.as_s)
      @globals = loaded["globals"].as_a.map(&.as_s)
      @memories = loaded["memories"].as_a.map(&.as_s)
    end

    def function(name : String) : Function?
      Function.new(self, name) if @functions.includes?(name)
    end

    def global(name : String) : Global?
      Global.new(self, name) if @globals.includes?(name)
    end

    # The name of an exported memory, if the module exports one by that name.
    def memory(name : String) : String?
      name if @memories.includes?(name)
    end

    # Calls an export, answering each import it makes, in order, until it
    # returns. A trap raises, as an in-process runtime's would.
    def call(name : String, args : Array) : Int32?
      send({op: "call", fn: name, args: args})
      loop do
        message = receive
        case message["op"].as_s
        when "import" then send({op: "reply", value: @spec.import(message["name"].as_s, message["args"].as_a.map(&.as_i))})
        when "result" then return message["value"].as_i?
        when "trap"   then raise "WebAssembly trap in #{name}: #{message["message"].as_s}"
        else               raise "wasm_bridge: unexpected #{message}"
        end
      end
    end

    def global_value(name : String) : Int32
      send({op: "global", name: name})
      receive["value"].as_i
    end

    # No finalizer: closing the pipe and waiting for node from inside the
    # garbage collector deadlocked the spec run. Node exits on its own when
    # its stdin closes, which Crystal does when the pipe's IO is collected,
    # and the spec process's exit reaps it.

    private def send(message) : Nil
      @process.input.puts(message.to_json)
      @process.input.flush
    end

    private def receive : JSON::Any
      line = @process.output.gets || raise "wasm_bridge ended early"
      JSON.parse(line)
    end
  end

  def load_wasm(file : Bytes) : Instance
    Instance.new(self, file)
  end

  # An import from the module, answered by the host, as the interpreter's
  # builtins are.
  def import(name : String, a : Array(Int32)) : Int32
    h = @host
    case name
    when "puts"
      @last_puts = "#{a[0]}"
      @puts_out << @last_puts
      h.puts(a[0])
      0
    when "tick"   then @ticks += a[0]; 0
    when "scan"   then h.scan(a[0], a[1])
    when "cannon" then h.cannon(a[0], a[1])
    when "drive"  then h.drive(a[0], a[1])
    when "damage" then h.damage
    when "speed"  then h.speed
    when "loc_x"  then h.loc_x
    when "loc_y"  then h.loc_y
    when "sleep"  then h.sleep
    when "rand"   then h.rand(a[0])
    when "sqrt"   then h.sqrt(a[0])
    when "sin"    then h.sin(a[0])
    when "cos"    then h.cos(a[0])
    when "tan"    then h.tan(a[0])
    when "atan"   then h.atan(a[0])
    else               raise "WASMSpec: no import #{name}"
    end
  end

  # Compile and run `source`; returns everything it printed. With `costs`
  # the module carries cycle accounting and `ticks` totals it.
  def run(source : String, costs : CrystalRobots::Compiler::Interpreter::Costs? = nil) : Array(String)
    program = CrystalRobots::Compiler::Parser.new(source).program
    i = load_wasm(CrystalRobots::Compiler::WASM_Emitter.new(program, costs).to_wasm)
    i.function("run").not_nil!.call
    @puts_out
  end
end

# The browser build (`crystal build --target wasm32-unknown-wasi
# src/browser.cr`, Phase 5b-1) is optional: specs
# that load it compile only under `-Dcrd_wasm32` (`crystal spec
# -Dcrd_wasm32`) and need `crystal run ci.cr -- --with-wasm32` to have
# built `site/crystal-robots.wasm` first; otherwise they are pending, not a
# link failure or a tolerated skip.
#
# Driving the module is delegated to `node spec/support/wasm32_check.mjs`,
# which runs it through the real `site/wasi-shim.js` -- the exact code the
# browser page loads, not a second WASI implementation that could drift
# out of sync. The wasmer Crystal shard (0.2.3) was tried first: its
# `Wasmer::Wasi` layer segfaults inside `wasi_env_new` after a handful of
# calls, and the lower-level `Function`/`ImportObject` API it also
# exposes crashes wasmer 4.4.0 itself (`fatal runtime error: Rust cannot
# catch foreign exceptions`) on any host import with zero results --
# which `proc_exit` (WASI's `(param i32) -> ()`) must be. Both reproduce
# outside this project's code, so wasm32_spec.cr does not depend on
# wasmer at all.
{% if flag?(:crd_wasm32) %}
  module Browser32
    MODULE_PATH         = "site/crystal-robots.wasm"
    CHECK_SCRIPT        = "spec/support/wasm32_check.mjs"
    BATTLE_CHECK_SCRIPT = "spec/support/wasm32_battle_check.mjs"
    EDITOR_CHECK_SCRIPT = "spec/support/wasm32_check_check.mjs"

    # Runs `source` through every pass in a temp file and returns the
    # parsed JSON report `crd_run` builds (see `src/browser.cr`), via
    # `spec/support/wasm32_check.mjs`.
    def self.run(source : String) : JSON::Any
      file = File.tempfile("crd-wasm32", ".cr")
      begin
        file.print(source)
        file.flush
        output = IO::Memory.new
        status = Process.run("node", [CHECK_SCRIPT, MODULE_PATH, file.path], output: output, error: STDERR)
        raise "node #{CHECK_SCRIPT} exited #{status.exit_code}" unless status.success?
        JSON.parse(output.to_s)
      ensure
        file.delete
      end
    end

    # Runs one match through `crd_battle_run` (`Battle::Field#run_stepwise`,
    # `src/battle/step_robot.cr`) and returns the parsed JSON report, via
    # `spec/support/wasm32_battle_check.mjs`. `robots` is 2 to 4
    # `{name, source}` pairs. `max_frames` mirrors `Browser.battle_run`'s
    # own request field (`src/browser.cr`); pass the same value used to
    # build a native comparison `Field` so frame counts and the rendered
    # skeleton are comparing the same downsample budget.
    def self.battle(robots : Array({String, String}), seed : UInt64, limit : Int64, cps : Int32 = 300, max_frames : Int32? = nil) : JSON::Any
      request = {
        robots:     robots.map { |(name, source)| {name: name, source: source} },
        seed:       seed,
        limit:      limit,
        cps:        cps,
        max_frames: max_frames,
      }.to_json
      file = File.tempfile("crd-wasm32-battle", ".json")
      begin
        file.print(request)
        file.flush
        output = IO::Memory.new
        status = Process.run("node", [BATTLE_CHECK_SCRIPT, MODULE_PATH, file.path], output: output, error: STDERR)
        raise "node #{BATTLE_CHECK_SCRIPT} exited #{status.exit_code}" unless status.success?
        JSON.parse(output.to_s)
      ensure
        file.delete
      end
    end

    # Runs `source` through `crd_check` (the editor's live-typing check,
    # Phase 6 -- `Browser.check` in `src/browser.cr`, never raising even
    # on a bad-but-still-typing source) and returns the parsed JSON
    # report, via `spec/support/wasm32_check_check.mjs`.
    def self.check(source : String) : JSON::Any
      file = File.tempfile("crd-wasm32-check", ".cr")
      begin
        file.print(source)
        file.flush
        output = IO::Memory.new
        status = Process.run("node", [EDITOR_CHECK_SCRIPT, MODULE_PATH, file.path], output: output, error: STDERR)
        raise "node #{EDITOR_CHECK_SCRIPT} exited #{status.exit_code}" unless status.success?
        JSON.parse(output.to_s)
      ensure
        file.delete
      end
    end
  end
{% end %}

macro wasm32_it(description, &block)
  {% if flag?(:crd_wasm32) %}
    it({{description}}) {{block}}
  {% else %}
    pending({{description}} + " (run with -Dcrd_wasm32 after crystal run ci.cr -- --with-wasm32)")
  {% end %}
end
