# ci.cr — the one CI command: everything the task pipeline, trunk-ops and a
# developer run before trusting a revision. Exits non-zero on any failure.
#
#   crystal run ci.cr --                 # build docs, build, spec, format, examples; needs
#                                         # `node` on PATH, which runs the specs that check
#                                         # compiled robots against the interpreter
#                                         # (spec/support/wasm_bridge.mjs)
#   crystal run ci.cr -- --with-wasm32   # also build site/crystal-robots.wasm (Phase 5b-1,
#                                         # the browser compiler), site/robots.json (the
#                                         # battle page's example-robot picker, Phase 5b-2)
#                                         # and site/cheat-sheet.json (the editor's cheat-
#                                         # sheet, Phase 6), then run their specs; installs
#                                         # wasm32-wasi-libs under ./.wasm32-wasi-libs; needs
#                                         # `node` on PATH (its specs drive the module through
#                                         # site/wasi-shim.js, the same code the browser loads)
#   crystal run ci.cr -- programs        # what it releases, as JSON (OCX's release route)
#   crystal run ci.cr -- build OUT ARCH  # everything above, then, only if all is green, the
#                                         # static crystal-robots, gate.txt and release.txt
#                                         # (each file's SHA-256) into OUT, absent or empty,
#                                         # for OCX's page deploy (patterns/stage.md); links
#                                         # Alpine's static libraries from $HOME/browser-rootfs
#                                         # (tools/browser-rootfs: browser_rootfs make-static)
#   crystal run ci.cr -- build-wasm OUT ARCH  # the same with --with-wasm32's gate, plus
#                                         # app.wasm (bin/crystal-robots-cgi.wasm, built a
#                                         # second time from a separate directory and compiler
#                                         # cache and refused unless both match), for OCX's
#                                         # four-file import (patterns/stage-wasm.md); OUT
#                                         # must end holding exactly those four files
#
# Settings are options, never environment variables. They may come anywhere
# among the arguments:
#   --threads N            limit the spec build's codegen threads, its largest
#                          memory peak, on a host short of memory
#   --root DIR             the Alpine root whose static libraries the release
#                          links (default $HOME/browser-rootfs); the stages pass
#                          tools/wasm-root's, the root ci_shims runs from
#   --crystal-wasm32 PROG  a compiler whose LLVM has the WebAssembly target, for
#                          hosts whose crystal lacks it (default crystal)
#   --github-annotations   report a failed crystal spec as GitHub Actions
#                          annotations (.github/workflows/pages.yml passes it)
#   --chromium PATH        the browser the headless specs use (a path or a name
#                          on PATH), written to spec/support/chromium.txt for
#                          the spec run. One that names nothing fails here,
#                          at start. Without --chromium the specs look on
#                          PATH, and go pending if no browser is found
#
# Every option value is checked here, before anything is built.
#
# Without --with-wasm32 the wasm32 specs are reported as pending with their
# reason, never as a tolerated failure. The specs that run compiled robots
# (they check them against the interpreter) always run, under node; a host
# without node fails here rather than skipping them. They used wasmer until
# Dec 2026, behind a --with-wasmer flag no gate passed, so nothing ran them.
# wasm32-wasi-libs is a plain tarball fetch, ported below as ordinary
# Crystal using HTTP::Client.
require "http/client"
require "file_utils"
require "digest/sha256"
require "json"

CHECKOUT = __DIR__

# The settings (see the header) and the other arguments, in order.
OPTIONS = {} of String => String
ARGS    = [] of String
begin
  arg_at = 0
  while arg_at < ARGV.size
    if ARGV[arg_at] == "--github-annotations"
      OPTIONS["--github-annotations"] = "yes"
      arg_at += 1
    elsif ARGV[arg_at].in?("--threads", "--root", "--crystal-wasm32", "--chromium")
      option_value = ARGV[arg_at + 1]?
      if option_value.nil? || option_value.empty? || option_value.starts_with?("--")
        STDERR.puts "#{ARGV[arg_at]} needs a value"
        exit 2
      end
      if ARGV[arg_at] == "--threads" && !option_value.to_i?.try(&.> 0)
        STDERR.puts "--threads #{option_value.inspect} is not a whole number above 0"
        exit 2
      end
      OPTIONS[ARGV[arg_at]] = option_value
      arg_at += 2
    else
      ARGS << ARGV[arg_at]
      arg_at += 1
    end
  end
end

def announce(name : String) : Nil
  puts
  puts "== #{name}"
end

def fail!(name : String, status : Process::Status) : NoReturn
  STDERR.puts "ci.cr: step failed: #{name} (exit #{status.exit_code})"
  exit(status.exit_code == 0 ? 1 : status.exit_code)
end

def exec!(name : String, command : String, args : Array(String) = [] of String,
          chdir : String = CHECKOUT, env : Process::Env = nil) : Nil
  status = Process.run(command, args, chdir: chdir, env: env,
    output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  fail!(name, status) unless status.success?
end

def step!(name : String, command : String, args : Array(String) = [] of String,
          chdir : String = CHECKOUT, env : Process::Env = nil) : Nil
  announce(name)
  exec!(name, command, args, chdir, env)
end

# Follows redirects itself: GitHub release assets 302 to a signed
# release-assets.githubusercontent.com URL.
def download(url : String, dest : String) : Nil
  current = url
  6.times do
    uri = URI.parse(current)
    client = HTTP::Client.new(uri)
    redirect_to = nil
    begin
      client.get(uri.request_target) do |response|
        if response.status.redirection?
          location = response.headers["Location"]? || raise "redirect from #{current} has no Location header"
          redirect_to = uri.resolve(location).to_s
        elsif response.status.success?
          File.open(dest, "w") do |file|
            IO.copy(response.body_io, file)
          end
        else
          raise "GET #{current} failed: HTTP #{response.status_code}"
        end
      end
    ensure
      client.close
    end
    return if redirect_to.nil?
    current = redirect_to.not_nil!
  end
  raise "too many redirects fetching #{url}"
end

# On GitHub Actions, a failed `crystal spec` as workflow annotations, which
# GitHub's API shows without a sign-in (the Pages workflow's log needs one):
# one per failing example at its file and line, and the output's last lines,
# where a compile error or the failures' details are.
def github_annotations(output : String, errors : String) : Nil
  escape = ->(text : String) { text.gsub('%', "%25").gsub('\r', "%0D").gsub('\n', "%0A") }
  output.scan(/(?m)^crystal spec (\S+?):(\d+) # (.*)$/) do |match|
    puts "::error file=#{match[1]},line=#{match[2]}::#{escape.call(match[3])}"
  end
  tail = (output + errors).lines.reject(&.blank?).last(40).join("\n")
  puts "::error title=crystal spec failed::#{escape.call(tail)}"
end

# The one Crystal every step runs: the specs, the native build and both WASM
# modules. It is set by the WASM side. The only Crystal we can pin by SHA-256
# whose LLVM has the WebAssembly target is Alpine's, and no Alpine branch has
# 1.19.x (3.23 has 1.18.2, edge 1.22.3). The wasm32 code is also verified
# against 1.18.2's behavior there (raise traps). So x86-1 and the stage run
# Alpine's 1.18.2 through tools/browser-rootfs/ci_shims.cr's crystal shim
# rather than the host's own Crystal, and the Pages workflow pins 1.18.2. A
# split (a spec using a newer API, as Time.instant did) fails here at once
# rather than on one host only. Moving on means changing this, the pinned
# root and the workflow together.
CRYSTAL_VERSION = "1.18.2"

def check_crystal_version!(command : String) : Nil
  output = IO::Memory.new
  status = Process.run(command, ["--version"], output: output, error: Process::Redirect::Close) rescue nil
  found = output.to_s[/Crystal (\S+)/, 1]?
  return if status.try(&.success?) && found == CRYSTAL_VERSION
  STDERR.puts "#{command} is Crystal #{found || "(not found)"}, not #{CRYSTAL_VERSION}: every step runs one Crystal (see CRYSTAL_VERSION in ci.cr); put tools/browser-rootfs/ci_shims.cr's crystal shim first on PATH"
  exit 1
end

# --crystal-wasm32 names a compiler whose LLVM has the WebAssembly target, for
# hosts whose crystal lacks it (tools/browser-rootfs/ci_shims.cr links one).
# Resolved to a full path once, so a relative name means the same program
# from the copy the reproduction builds in.
def wasm32_compiler : String
  name = OPTIONS["--crystal-wasm32"]? || "crystal"
  Process.find_executable(name) || abort "#{name} not found (--crystal-wasm32 or crystal on PATH)"
end

# The CGI as a WASI command. The output's file name is part of the module (the
# linker's name section), so every build of it, the reproduction too, writes
# bin/crystal-robots-cgi.wasm under its own directory.
CGI_WASM = "bin/crystal-robots-cgi.wasm"

def cgi_wasm_args(wasm32_libs : String) : Array(String)
  ["build", "--target", "wasm32-unknown-wasi", "src/cgi_wasm.cr", "-o", CGI_WASM,
   "--link-flags=-L#{File.join(wasm32_libs, "lib", "wasm32-wasi")}", "--release", "--no-debug"]
end

# Everything src/cgi_wasm.cr reads at compile time but the API docs: the
# source, the example robots its macros embed, and manifest.uuid; and
# README.md, which crystal docs renders into the docs' index. It requires
# no shard, so lib/ stays out. The docs (docs-api) are not copied but built
# again in the copy, so a stale or path-dependent docs-api can't pass. A file
# missing here that the build does read fails the copy's build or gives a
# different module, so the comparison below fails rather than passing on a
# partial copy.
CGI_WASM_INPUTS = %w[src examples manifest.uuid README.md]

# Builds the CGI module a second time, from a copy of its inputs in a fresh
# directory with its own compiler cache, and refuses unless it matches
# `staged`, the gate's build already copied into the release, byte for byte.
# Comparing the staged copy means the release ships exactly the bytes that
# were reproduced. The scratch directory sits beside the checkout, so a
# compiler that sees the checkout (ci_shims binds $HOME) sees it too.
def reproduce_cgi_wasm(wasm32_libs : String, staged : String) : Nil
  announce("reproduce #{CGI_WASM} from a separate directory and compiler cache")
  scratch = File.tempname(".crystal-robots-reproduce", "", dir: File.dirname(CHECKOUT))
  Dir.mkdir(scratch) # fails if it exists: nothing in it predates this build
  begin
    copy = File.join(scratch, "tree")
    FileUtils.mkdir_p(File.join(copy, "bin"))
    CGI_WASM_INPUTS.each do |name|
      source = File.join(CHECKOUT, name)
      abort "#{source} is missing: the reproduction needs it" unless File.exists?(source)
      FileUtils.cp_r(source, File.join(copy, name))
    end
    exec!("build-docs in the copy", File.join(CHECKOUT, "bin", "crystal-robots"), ["build-docs"], chdir: copy,
      env: {"CRYSTAL_CACHE_DIR" => File.join(scratch, "cache")})
    exec!("reproduce #{CGI_WASM}", wasm32_compiler, cgi_wasm_args(wasm32_libs), chdir: copy,
      env: {"CRYSTAL_CACHE_DIR" => File.join(scratch, "cache")})
    second = File.join(copy, CGI_WASM)
    abort "the reproduction wrote no #{CGI_WASM}" unless File.exists?(second)
    sums = [staged, second].map { |path| Digest::SHA256.hexdigest(File.read(path).to_slice) }
    abort "#{CGI_WASM} did not reproduce: #{sums[0]} in the gate, #{sums[1]} from the copy" unless sums[0] == sums[1]
    puts "#{CGI_WASM} reproduced: sha256 #{sums[0]}"
  ensure
    FileUtils.rm_rf(scratch)
  end
end

# Ported from scripts/install_wasm32_wasi_libs.sh: downloads the pinned
# wasm-libs release (https://github.com/lbguilherme/wasm-libs), verifies
# the extraction produced the expected layout, and installs lib/ and
# include/ under `dest`. Pinned so a new upstream release cannot change
# what CI links against silently.

def install_wasm32_wasi_libs(version : String, sha256 : String, dest : String) : Nil
  asset = "wasm32-wasi-sysroot.tar.gz"
  url = "https://github.com/lbguilherme/wasm-libs/releases/download/#{version}/#{asset}"
  FileUtils.mkdir_p(dest)
  # The archive stays in dest and is checked against the pin on every run;
  # lib/ and include/ are unpacked from it afresh each time, so nothing used
  # is older than the check (How we build §4). A kept archive that doesn't
  # match is refused, not replaced (§5).
  archive = File.join(dest, asset)
  unless File.exists?(archive)
    puts "Downloading wasm32-wasi-libs #{version} into #{dest}"
    partial = archive + ".part"
    download(url, partial)
    actual = Digest::SHA256.hexdigest(File.read(partial).to_slice)
    unless actual == sha256
      File.delete(partial)
      raise "#{url}: sha256 #{actual}, pinned #{sha256}"
    end
    File.rename(partial, archive)
  end
  actual = Digest::SHA256.hexdigest(File.read(archive).to_slice)
  raise "#{archive}: sha256 #{actual}, pinned #{sha256}; delete it to download the pinned file again" unless actual == sha256
  tmp_dir = File.tempname("wasm32-wasi-libs")
  FileUtils.mkdir_p(tmp_dir)
  begin
    extracted = File.join(tmp_dir, "wasm32-wasi-sysroot")
    status = Process.run("tar", ["-xzf", archive, "-C", tmp_dir])
    raise "failed to extract #{archive}" unless status.success?
    raise "#{extracted} missing lib/ or include/ after extraction" unless Dir.exists?(File.join(extracted, "lib")) && Dir.exists?(File.join(extracted, "include"))
    FileUtils.rm_rf(File.join(dest, "lib"))
    FileUtils.rm_rf(File.join(dest, "include"))
    FileUtils.mv(File.join(extracted, "lib"), File.join(dest, "lib"))
    FileUtils.mv(File.join(extracted, "include"), File.join(dest, "include"))
  ensure
    FileUtils.rm_rf(tmp_dir)
  end
  puts "wasm32-wasi-libs #{version}: #{archive} sha256 #{actual}, as pinned; unpacked into #{dest}"
end

# OCX's release route ("What a project says it releases", as ocx-console's
# ci.cr follows it): the program it releases, built static, as a CGI.
ARCHITECTURES = %w(x86_64)
RELEASED      = "crystal-robots"
# The Alpine root whose static libraries the release links: --root when
# given (the same root ci_shims runs the wasm32 tools from, as
# patterns/stage-wasm.md gives tools/wasm-root's), else
# $HOME/browser-rootfs (browser_rootfs make-static, patterns/stage.md).
STATIC_LIBS = File.join(OPTIONS["--root"]? || File.join(Path.home, "browser-rootfs"), "usr", "lib")

# An explicit --chromium must name a browser that exists: asked for, it must
# run, so it fails now rather than turning the specs pending. It is resolved
# here, against the caller's directory or PATH, to the absolute path the
# specs are given, since they run in CHECKOUT.
if chromium = OPTIONS["--chromium"]?
  found = if chromium.includes?('/')
            path = File.expand_path(chromium)
            path if File.file?(path) && File::Info.executable?(path)
          else
            Process.find_executable(chromium).try { |p| File.expand_path(p) }
          end
  abort "ci.cr: --chromium #{chromium}: no such browser" unless found
  OPTIONS["--chromium"] = found
end

if ARGS == ["programs"]
  puts [{name: RELEASED, source: "src/cli.cr", kinds: %w(cgi), architectures: ARCHITECTURES}].to_json
  exit 0
end

# A spec/support/chromium.txt left by an earlier, killed run would pick the
# browser for this one; the spec run below writes its own (see --chromium).
# After `programs`, which runs no specs and so must leave it alone. Two
# gate runs in one checkout at once are not supported (they share bin/,
# lib/ and site/ too).
File.delete?(File.join(CHECKOUT, "spec", "support", "chromium.txt"))

# `build OUT ARCH`: checked before the long gate, so a wrong call fails at once.
release_dir = nil.as(String?)
# build-wasm: the same release plus app.wasm, the CGI as a WASI module, for
# OCX's four-file import (patterns/stage-wasm.md).
release_wasm = ARGS.first? == "build-wasm"
if ARGS.first? == "build" || release_wasm
  unless ARGS.size == 3
    STDERR.puts "usage: crystal run ci.cr -- #{ARGS.first} OUT ARCH"
    exit 2
  end
  arch = ARGS[2]
  host = `uname -m`.strip
  abort "unsupported architecture #{arch}; supported: #{ARCHITECTURES.join(", ")}" unless ARCHITECTURES.includes?(arch)
  abort "architecture #{arch} is not this host's #{host}" unless arch == host
  release_dir = File.expand_path(ARGS[1])
  if File.exists?(release_dir) && !(Dir.exists?(release_dir) && Dir.empty?(release_dir))
    abort "#{release_dir} exists and is not an empty directory"
  end
  abort "no static libraries at #{STATIC_LIBS}: make them with tools/browser-rootfs (browser_rootfs make-static)" unless Dir.exists?(STATIC_LIBS)
end

# A WebAssembly release runs the wasm32 specs too, the route spec among them:
# every route answered by app.wasm as by the native CGI, byte for byte.
with_wasm32 = release_wasm
(release_dir ? [] of String : ARGS).each do |arg|
  case arg
  when "--with-wasm32" then with_wasm32 = true
  else
    STDERR.puts "unknown option: #{arg}"
    exit 2
  end
end

announce("check Crystal #{CRYSTAL_VERSION}")
check_crystal_version!("crystal")

announce("shards install")
quiet = Process.run("shards", ["install", "--without-development"], chdir: CHECKOUT,
  output: Process::Redirect::Close, error: Process::Redirect::Close)
unless quiet.success?
  exec!("shards install", "shards", ["install"])
end

announce("check manifest.uuid")
# Without it the shipped binary reports "unknown" for --version and
# /version, which defeats comparing a deploy against trunk, so the release
# build (below) refuses to ship that way; `crystal build`/`shards build`
# run by hand outside ci.cr still fall back to "unknown", which is fine
# for local dev.
#
# A plain `git clone` (the GitHub mirror .github/workflows/pages.yml runs
# ci.cr from) never has manifest.uuid: it is a Fossil checkout artifact,
# not a versioned file (.fossil-settings/ignore-glob). The mirror's git
# history is exported straight from Fossil, one commit per check-in, so
# the git commit HEAD is on identifies the same revision manifest.uuid
# would; use it there instead of failing outright.
#
# Before the bootstrap build, so every binary this run builds, including
# the one that runs build-docs here and in the reproduction, carries the
# same check-in in its version (and the docs' project version).
manifest_path = File.join(CHECKOUT, "manifest.uuid")
manifest_missing = -> { !File.exists?(manifest_path) || File.size(manifest_path) == 0 }
if manifest_missing.call && Dir.exists?(File.join(CHECKOUT, ".git"))
  head = IO::Memory.new
  status = Process.run("git", ["rev-parse", "HEAD"], chdir: CHECKOUT,
    output: head, error: Process::Redirect::Inherit)
  File.write(manifest_path, head.to_s.strip) if status.success? && !head.to_s.strip.empty?
end
if manifest_missing.call
  STDERR.puts "manifest.uuid is missing or empty; run 'fossil setting manifest on' and check out from Fossil so the release build carries a check-in"
  exit 1
end

step!("bootstrap build", "shards", ["build"])

step!("build-docs (before the final build, so the binary embeds them)",
  "bin/crystal-robots", ["build-docs"])

step!("shards build", "shards", ["build"])

spec_flags = [] of String
# --threads N limits the spec build's codegen threads, its largest memory
# peak, on a host short of memory.
if threads = OPTIONS["--threads"]?
  spec_flags.concat(["--threads", threads])
end

announce("check for node (runs the specs that check compiled robots against the interpreter)")
unless Process.find_executable("node")
  STDERR.puts "node is required on PATH: the specs that check compiled robots against the interpreter run under it (spec/support/wasm_bridge.mjs)"
  exit 1
end

if with_wasm32
  announce("check the WASM compiler is Crystal #{CRYSTAL_VERSION}")
  check_crystal_version!(wasm32_compiler)

  exec!("node --version", "node", ["--version"])

  announce("check for wasm-ld (the lld package; Crystal needs it to link the wasm32 target)")
  if Process.find_executable("wasm-ld").nil?
    STDERR.puts "wasm-ld is required on PATH for --with-wasm32; install the lld package"
    exit 1
  end

  announce("wasm32-wasi-libs 0.0.3")
  wasm32_libs = File.join(CHECKOUT, ".wasm32-wasi-libs")
  # The release asset's SHA-256, so a re-uploaded asset under the same tag
  # fails here instead of changing what crystal-robots.wasm links.
  install_wasm32_wasi_libs("0.0.3", "d3e5cb2c4e9127856fa2fb8f69f88e76cf02554c20b3c426ddb1c7f4c426f641", wasm32_libs)

  announce("build site/crystal-robots.wasm (the browser compiler, Phase 5b-1)")
  FileUtils.mkdir_p(File.join(CHECKOUT, "site"))
  exec!("build site/crystal-robots.wasm", wasm32_compiler, [
    "build", "--target", "wasm32-unknown-wasi", "src/browser.cr",
    "-o", "site/crystal-robots.wasm",
    "--link-flags=-L#{File.join(wasm32_libs, "lib", "wasm32-wasi")}",
    "--release", "--no-debug",
  ])
  wasm_size = File.size(File.join(CHECKOUT, "site", "crystal-robots.wasm"))
  puts "site/crystal-robots.wasm: #{wasm_size} bytes"

  announce("build bin/crystal-robots-cgi.wasm (the Fossil CGI as a WASI command)")
  FileUtils.mkdir_p(File.join(CHECKOUT, "bin"))
  # Removed first, so the module a release stages is this build's.
  FileUtils.rm_rf(File.join(CHECKOUT, CGI_WASM))
  exec!("build bin/crystal-robots-cgi.wasm", wasm32_compiler, cgi_wasm_args(wasm32_libs))
  abort "the wasm32 build wrote no #{CGI_WASM}" unless File.exists?(File.join(CHECKOUT, CGI_WASM))

  step!("build site/robots.json (the battle page's example-robot picker, Phase 5b-2)",
    "crystal", ["run", "scripts/build_robots_json.cr"])

  step!("build site/cheat-sheet.json (the browser editor's cheat-sheet, Phase 6)",
    "crystal", ["run", "scripts/build_cheat_sheet.cr"])

  spec_flags << "-Dcrd_wasm32"
end

announce("check that libyaml links (spec/workflow_spec.cr requires \"yaml\")")
yaml_check_dir = File.tempname("yaml-check")
FileUtils.mkdir_p(yaml_check_dir)
begin
  yaml_check_src = File.join(yaml_check_dir, "check.cr")
  File.write(yaml_check_src, %(require "yaml"\n))
  yaml_check_bin = File.join(yaml_check_dir, "check")
  status = Process.run("crystal", ["build", yaml_check_src, "-o", yaml_check_bin],
    chdir: CHECKOUT, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  unless status.success?
    STDERR.puts "libyaml is required to link \"yaml\" (crystal spec needs it); install the development package: yaml-dev on Alpine/apk, libyaml-dev on Debian/Ubuntu/apt"
    exit 1
  end
ensure
  FileUtils.rm_rf(yaml_check_dir)
end

announce("crystal spec #{spec_flags.join(" ")}")
spec_output = IO::Memory.new
spec_errors = IO::Memory.new
# --chromium reaches the specs through spec/support/chromium.txt (see
# spec_chromium in spec/spec_helper.cr), written for this run only.
chromium_choice = File.join(CHECKOUT, "spec", "support", "chromium.txt")
File.delete?(chromium_choice)
if chromium = OPTIONS["--chromium"]?
  File.write(chromium_choice, chromium + "\n")
end
spec_status = begin
  Process.run("crystal", ["spec"] + spec_flags, chdir: CHECKOUT,
    output: IO::MultiWriter.new(STDOUT, spec_output), error: IO::MultiWriter.new(STDERR, spec_errors))
ensure
  File.delete?(chromium_choice)
end
unless spec_status.success?
  github_annotations(spec_output.to_s, spec_errors.to_s) if OPTIONS.has_key?("--github-annotations")
  fail!("crystal spec", spec_status)
end
spec_counts = spec_output.to_s.lines.reverse.find(&.includes?("examples,")).to_s.strip

step!("crystal tool format --check", "crystal", ["tool", "format", "--check", "src", "spec", "scripts", "tools/try_it", "ci.cr"])

announce("example robots build natively with the prelude")
FileUtils.mkdir_p(File.join(CHECKOUT, "bin"))
Dir.glob(File.join(CHECKOUT, "examples", "*.cr")).sort.each do |robot|
  name = File.basename(robot, ".cr")
  exec!("example #{name}", "crystal",
    ["build", "--prelude=../src/prelude", "#{name}.cr", "-o", "../bin/example-#{name}"],
    chdir: File.join(CHECKOUT, "examples"))
end

announce("CLI smoke")
cli = File.join(CHECKOUT, "bin", "crystal-robots")

def smoke!(cli : String, args : Array(String), discard_output : Bool) : Nil
  status = Process.run(cli, args, chdir: CHECKOUT,
    output: discard_output ? Process::Redirect::Close : Process::Redirect::Inherit,
    error: Process::Redirect::Inherit)
  fail!("CLI smoke: #{args.join(" ")}", status) unless status.success?
end

smoke!(cli, ["-v"], true)
smoke!(cli, ["-t", "examples/test.cr"], true)
smoke!(cli, ["-c", "examples/test.cr", "-o", "bin/test.wasm"], false)
smoke!(cli, ["-m", "1", "-l", "3000", "examples/counter.cr", "examples/target.cr"], true)

suffix = String.build do |s|
  s << " (with wasm32)" if with_wasm32
end
puts
puts "== ci.cr: all green#{suffix}"

# The release, only now that everything above is green. Run with no
# arguments and an empty environment, the program gives its usage, as
# OCX's import checks before it takes a release.
if release_dir
  announce("release: static #{RELEASED}")
  gate = "green at #{Time.utc.to_rfc3339}: crystal spec #{spec_counts}; format check clean; examples and CLI smoke pass"
  temporary = File.tempname(".#{RELEASED}-build", "", dir: File.dirname(release_dir))
  Dir.mkdir(temporary)
  begin
    program = File.join(temporary, RELEASED)
    exec!("static build", "crystal", ["build", "--release", "--static", "--no-debug",
                                      "--link-flags", "-L#{STATIC_LIBS} -llzma -s", "src/cli.cr", "-o", program])
    answer = `env -i #{program} 2>&1`
    # As import smokes it: its output must hold the usage; with no robot
    # files the command line exits 1, which import does not look at.
    abort "#{RELEASED} didn't answer as it should: #{answer}" unless answer.includes?("usage: #{RELEASED}")
    released = [RELEASED, "gate.txt"]
    if release_wasm
      staged = File.join(temporary, "app.wasm")
      FileUtils.cp(File.join(CHECKOUT, CGI_WASM), staged)
      reproduce_cgi_wasm(wasm32_libs.not_nil!, staged)
      gate += "; app.wasm reproduced byte for byte from a separate directory and compiler cache"
      released << "app.wasm"
    end
    File.write(File.join(temporary, "gate.txt"), gate + "\n")
    inventory = released.map { |name| "#{Digest::SHA256.hexdigest(File.read(File.join(temporary, name)).to_slice)}  #{name}" }
    File.write(File.join(temporary, "release.txt"), inventory.join("\n") + "\n")
    if release_wasm
      # OCX's importer takes exactly these four files, each a regular file;
      # anything more makes the stage unimportable, so refuse here rather
      # than there.
      expected = (released + ["release.txt"]).sort
      actual = Dir.children(temporary).sort
      abort "release folder holds #{actual.join(", ")}, not exactly #{expected.join(", ")}" unless actual == expected
      expected.each do |name|
        abort "#{name} in the release is not a regular file" unless File.info(File.join(temporary, name), follow_symlinks: false).file?
      end
    end
    Dir.delete(release_dir) if Dir.exists?(release_dir)
    File.rename(temporary, release_dir)
  ensure
    FileUtils.rm_rf(temporary) if Dir.exists?(temporary)
  end
  puts "built into #{release_dir}"
end
