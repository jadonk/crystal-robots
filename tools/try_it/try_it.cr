# try_it: keeps the blog's "Try it" blocks true. For each block in
# site/blog/index.html it clones the project at the block's commit, runs the
# block's commands as written, and compares what they print with the block's
# "What you'll see", allowing differences only where the page marks them
# (tools/try_it/blocks.cr describes the marks and the matching rules).
#
#   crystal run tools/try_it/try_it.cr -- --list
#   crystal run tools/try_it/try_it.cr -- [--only ID]... [--keep] [OPTIONS]
#
# Not part of ci.cr: a full run takes hours. spec/try_it_blocks_spec.cr, which
# ci.cr runs, only checks that every block parses and its marks are well formed.
#
# Each block runs with /bin/sh (set -e unless data-fails) on a
# pseudo-terminal, as a reader's terminal is, inside an Alpine root under
# bwrap: the root read-only, the block's own folder (clone, HOME, /tmp)
# writable at /mnt, its own PID namespace so nothing outlives it, with
# nice -n 19 and ionice -c3. The folder WORK/ID is removed afterwards (--keep
# leaves it); the output stays in WORK/logs/ID.log.
#
# OPTIONS (settings are options, never environment variables):
#   --repo URL            what to clone (default the blog's GitHub repository,
#                         https://github.com/jadonk/crystal-robots.git; on
#                         x86-1, give --repo /workspace/cr.git, its mirror)
#   --root DIR            root for blocks without browser (tools/wasm-root's
#                         pinned Alpine root); needed to run any block
#   --browser-root DIR    root for data-needs="browser" (it must also hold
#                         git, crystal, shards and node); needed to run one
#   --work DIR            where clones and logs go (never /tmp, which may be
#                         RAM); needed to run any block
#   These three have no default: nothing is read from $HOME or any other
#   environment variable (How we build §6).
#   --minutes N           time limit per block (default 60)
#   --long-minutes N      time limit for data-needs="long" (default 480)
#
# A block whose root lacks what it needs is reported as CAN'T RUN, naming the
# missing file, not as a failure. Exit status: 1 if a block failed, else 2 if
# one couldn't run, else 0.
#
# Every block runs in the reader root: the gate's pinned packages plus curl
# (A.3, the blocks continuing from it, and the CI runs with --with-wasmer) and
# Chromium (the browser blocks), pinned in tools/wasm-root/
# toolchain-reader-ARCH.txt. Make it once and point both root options at it:
#
#   crystal build tools/wasm-root/wasm_root.cr -o wasm_root
#   ./wasm_root make $HOME/reader-root --reader
#   crystal run tools/try_it/try_it.cr -- --only ID \
#     --root $HOME/reader-root --browser-root $HOME/reader-root \
#     --work $HOME/try-it-work
#
# The gate's own root (wasm_root make without --reader) has no curl or
# Chromium, so there those blocks report CAN'T RUN.
#
# Known limits (besides blocks.cr's): two runs of the same block at once
# share WORK/ID and its log and spoil each other; run one try_it at a time.
# Ctrl-C is not handled: it can leave a clone running (git runs in its own
# process group) and WORK/ID behind; remove that folder by hand.

require "file_utils"
require "./blocks"

lib LibPty
  O_NOCTTY = 0o400 # Linux, x86_64 and aarch64
  fun posix_openpt(flags : LibC::Int) : LibC::Int
  fun grantpt(fd : LibC::Int) : LibC::Int
  fun unlockpt(fd : LibC::Int) : LibC::Int
  fun ptsname(fd : LibC::Int) : LibC::Char*
end

module TryIt
  PAGE = File.expand_path("../../site/blog/index.html", __DIR__)
  # Where the block's folder appears inside the root (Alpine's empty /mnt).
  INSIDE = "/mnt"

  # The settings, from the command line (see OPTIONS in the header).
  class Options
    property repo = "https://github.com/jadonk/crystal-robots.git"
    setter root : Path? = nil
    setter browser_root : Path? = nil
    setter work : Path? = nil
    property minutes = 60
    property long_minutes = 480
    property? keep = false

    # Read only when a run needs them, so --list needs none of them.
    def root : Path
      @root || abort("try_it: --root DIR is needed to run a block (tools/wasm-root's root)")
    end

    def browser_root : Path
      @browser_root || abort("try_it: --browser-root DIR is needed to run a data-needs=\"browser\" block")
    end

    def work : Path
      @work || abort("try_it: --work DIR is needed to run a block (where clones and logs go)")
    end
  end

  # What STEPS need together: a block needs what the blocks it continues
  # from need.
  def self.needs(steps : Array(Block)) : Array(String)
    steps.flat_map(&.needs).uniq
  end

  def self.root_for(needs : Array(String), options : Options) : Path
    needs.includes?("browser") ? options.browser_root : options.root
  end

  # The architecture try_it was built for, which is the root's: blocks run
  # natively inside it.
  ARCH = {{ flag?(:x86_64) ? "x86_64" : flag?(:aarch64) ? "aarch64" : "other" }}

  # What ROOT lacks for NEEDS: missing paths, and anything the architecture
  # rules out.
  def self.missing(root : Path, needs : Array(String)) : Array(String)
    wanted = %w[bin/sh usr/bin/git usr/bin/crystal usr/bin/shards usr/bin/node mnt tmp]
    wanted << "usr/bin/chromium-browser" if needs.includes?("browser")
    wanted << "usr/bin/curl" if needs.includes?("curl")
    # Not followed: an absolute link (/bin/sh -> /bin/busybox) points into
    # the root, not at the host's file of that name.
    gone = wanted.reject { |path| File.info?(root / path, follow_symlinks: false) }.map { |path| (root / path).to_s }
    # wasmer 4.4.0 publishes a musl build only for x86_64 (its installer
    # stops with "Your platform is not yet supported"). Checks run on
    # aarch64-1 and no x86_64 builder runs try_it today, so the 32 blocks
    # needing wasmer go unchecked, not checked elsewhere. They teach a tool
    # trunk has since replaced with node; neither a glibc aarch64 root nor a
    # musl aarch64 wasmer built from source is planned (Dec 19, 2026).
    gone << "wasmer 4.4.0 has no linux-musl-#{ARCH} build" if needs.includes?("wasmer") && ARCH != "x86_64"
    gone
  end

  def self.limit(needs : Array(String), options : Options) : Time::Span
    (needs.includes?("long") ? options.long_minutes : options.minutes).minutes
  end

  # Runs ARGV with these streams, killing it after LIMIT. The status, or nil
  # when it was stopped. With GROUP, ARGV starts in its own process group
  # (setsid; the child is no group leader, so setsid execs without forking)
  # and the whole group is killed, so helpers such as git-remote-https go too.
  def self.run_limited(argv : Array(String), limit : Time::Span, output : IO, error : IO, group = false) : Process::Status?
    # setsid is required; main checks for it before any work directory exists.
    argv = ["setsid"] + argv if group
    process = Process.new(argv[0], argv[1..], input: Process::Redirect::Close, output: output, error: error)
    exited = Channel(Process::Status).new(1)
    spawn { exited.send(process.wait) }
    select
    when status = exited.receive
      status
    when timeout(limit)
      if group
        LibC.kill(-process.pid, Signal::KILL.value)
      else
        process.signal(Signal::KILL) rescue nil
      end
      exited.receive
      nil
    end
  end

  # Runs ARGV (with LIMIT) with a pseudo-terminal as its stdout and stderr, as
  # a reader's terminal is (shards, for one, prints "I: " before each line
  # only when it isn't), copying what it prints to LOG. The status, or nil
  # when it was stopped.
  def self.on_terminal(argv : Array(String), limit : Time::Span, log : IO) : Process::Status?
    master = LibPty.posix_openpt(LibC::O_RDWR | LibPty::O_NOCTTY)
    raise RuntimeError.from_errno("posix_openpt") if master < 0
    reader = IO::FileDescriptor.new(master)
    writer = nil
    begin
      raise RuntimeError.from_errno("grantpt") unless LibPty.grantpt(master) == 0
      raise RuntimeError.from_errno("unlockpt") unless LibPty.unlockpt(master) == 0
      slave = LibC.open(LibPty.ptsname(master), LibC::O_RDWR | LibPty::O_NOCTTY | LibC::O_CLOEXEC)
      raise RuntimeError.from_errno("open pty") if slave < 0
      writer = IO::FileDescriptor.new(slave)
      done = Channel(Exception?).new(1)
      spawn do
        buffer = Bytes.new(4096)
        failure = nil
        begin
          loop do
            n = begin
              reader.read(buffer)
            rescue ex : IO::Error
              # EIO is the end: every writer has closed the terminal.
              raise ex unless ex.os_error == Errno::EIO
              0
            end
            break if n == 0
            log.write(buffer[0, n])
          end
        rescue ex
          failure = ex
        end
        done.send(failure)
      end
      status = run_limited(argv, limit, writer, writer)
      writer.close
      # The PID namespace ends with the shell, so the terminal closes at once.
      select
      when failure = done.receive
        raise failure if failure
      when timeout(1.minute)
        raise "the terminal stayed open a minute after the block ended"
      end
      status
    ensure
      writer.try(&.close) unless writer.try(&.closed?)
      reader.close unless reader.closed?
    end
  end

  # The line printed before each step's output.
  def self.marker(block : Block) : String
    "===== try_it: #{block.id} starts here ====="
  end

  # STEPS as one script: each step under set -e and pipefail (a failing
  # command anywhere in a pipeline counts) unless it is data-fails. Before a
  # step's commands, its file blocks are copied into the checkout from
  # INSIDE/files/K (see stage_files); their names are plain (FILE_NAME).
  def self.script(steps : Array(Block)) : String
    steps.each_with_index.join do |step, k|
      copies = step.files.join { |name, _| "cp '#{INSIDE}/files/#{k}/#{name}' '#{name}' || exit 1\n" }
      "#{step.fails? ? "set +e +o pipefail" : "set -e -o pipefail"}\n#{copies}echo '#{marker(step)}'\n#{step.commands}\n"
    end
  end

  # Writes each step's file blocks, as shown, to DIR/files/K/NAME, K being the
  # step's place in the chain.
  def self.stage_files(steps : Array(Block), dir : Path) : Nil
    steps.each_with_index do |step, k|
      step.files.each do |name, text|
        FileUtils.mkdir_p(dir / "files" / k.to_s)
        File.write(dir / "files" / k.to_s / name, text.ends_with?('\n') ? text : text + "\n")
      end
    end
  end

  # Runs STEPS (earlier blocks, then BLOCK) in one shell in a fresh clone;
  # nil when BLOCK's output matches and it exits as it should, else why not.
  def self.run(block : Block, steps : Array(Block), options : Options) : String?
    needs = needs(steps)
    root = root_for(needs, options)
    limit = limit(needs, options)
    work = options.work
    dir = work / block.id
    FileUtils.rm_rf(dir)
    clone = dir / "crystal-robots"
    log_path = work / "logs" / "#{block.id}.log"
    begin
      FileUtils.mkdir_p([dir / "home", dir / "tmp", work / "logs"])
      repo = options.repo
      git = run_limited(["git", "clone", "-q", repo, clone.to_s], 15.minutes, STDOUT, STDERR, group: true)
      return "git clone #{repo} #{git ? "failed" : "took over 15 minutes"}" unless git.try(&.success?)
      git = run_limited(["git", "-C", clone.to_s, "checkout", "-q", steps.first.commit], 5.minutes, STDOUT, STDERR, group: true)
      return "git checkout #{steps.first.commit} failed (is it in #{repo}?)" unless git.try(&.success?)
      stage_files(steps, dir)
      File.write(dir / "commands.sh", script(steps))
      argv = [] of String
      argv.concat(["nice", "-n", "19"]) if Process.find_executable("nice")
      argv.concat(["ionice", "-c3"]) if Process.find_executable("ionice")
      argv.concat(["bwrap", "--unshare-user", "--uid", "0", "--gid", "0",
                   "--unshare-pid", "--die-with-parent",
                   "--ro-bind", root.to_s, "/",
                   "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/dev/shm",
                   "--bind", dir.to_s, INSIDE,
                   "--bind", (dir / "tmp").to_s, "/tmp",
                   "--clearenv",
                   "--setenv", "HOME", "#{INSIDE}/home",
                   "--setenv", "PATH", "/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                   "--chdir", "#{INSIDE}/crystal-robots",
                   "--", "/bin/sh", "#{INSIDE}/commands.sh"])
      status = File.open(log_path, "w") { |log| on_terminal(argv, limit, log) }
      return "stopped after #{limit.total_minutes.to_i} minutes\n  whole output: #{log_path}" unless status
      real = normalize(File.read(log_path))
      start = real.rindex(marker(block))
      problem = if start.nil?
                  "the block's commands never started: an earlier block stopped (exit #{status.exit_code})"
                else
                  compare(block.output, real[(start + 1)..]).try { |d| "#{d}\n  (real lines count from the block's first command)" }
                end
      problem ||= "exited #{status.exit_code}; only a data-fails block may fail" unless block.fails? || status.success?
      "#{problem}\n  whole output: #{log_path}" if problem
    ensure
      FileUtils.rm_rf(dir) unless options.keep?
    end
  end

  def self.main(args : Array(String)) : Int32
    only = [] of String
    list = false
    options = Options.new
    usage = "usage: try_it [--only ID]... [--list] [--keep] [--repo URL] [--root DIR] [--browser-root DIR] [--work DIR] [--minutes N] [--long-minutes N]"
    i = 0
    # An option's value is the next argument; a missing one (nothing, empty,
    # or the next option, as in --work --keep) is an error.
    value = ->(name : String) do
      given = args[i += 1]?
      abort("#{name} needs a value\n#{usage}") if given.nil? || given.empty? || given.starts_with?("--")
      given
    end
    minutes = ->(name : String) { (v = value.call(name)).to_i?.try { |n| n if n > 0 } || abort("#{name} #{v.inspect} is not a whole number of minutes") }
    while i < args.size
      case args[i]
      when "--only"         then only << value.call("--only")
      when "--list"         then list = true
      when "--keep"         then options.keep = true
      when "--repo"         then options.repo = value.call("--repo")
      when "--root"         then options.root = Path[value.call("--root")].expand
      when "--browser-root" then options.browser_root = Path[value.call("--browser-root")].expand
      when "--work"         then options.work = Path[value.call("--work")].expand
      when "--minutes"      then options.minutes = minutes.call("--minutes")
      when "--long-minutes" then options.long_minutes = minutes.call("--long-minutes")
      else                       abort(usage)
      end
      i += 1
    end

    blocks = parse(File.read(PAGE))
    unknown = only - blocks.map(&.id)
    abort("try_it: no block #{unknown.join(", ")} (see --list)") unless unknown.empty?
    selected = only.empty? ? blocks : blocks.select { |b| only.includes?(b.id) }
    chains = selected.map { |b| {b, chain(b, blocks)} }

    if list
      chains.each do |b, steps|
        varies = b.output.sum(&.pieces.count(&.is_a?(Vary)))
        label = steps.is_a?(String) ? b.needs_label : (needs(steps).join(" ").presence || "none")
        puts "#{b.id.ljust(44)} #{b.short}  needs #{label.ljust(17)} #{varies} vary  line #{b.line_number}#{b.after ? "  after #{b.after}" : ""}#{b.fails? ? "  fails" : ""}"
        puts "  problem: #{steps}" if steps.is_a?(String)
      end
      return 0
    end

    broken = chains.select { |_, steps| steps.is_a?(String) }
    unless broken.empty?
      broken.each { |b, steps| STDERR.puts "#{b.id}: #{steps}" }
      return 1
    end

    # Without setsid a clone timeout would leave git-remote-https running.
    abort "try_it: setsid is required (util-linux or busybox)" unless Process.find_executable("setsid")
    # Every run needs --work: refuse before announcing one (root and
    # browser root are checked per block, by root_for, before "running").
    options.work
    failed = 0
    unrunnable = 0
    chains.each do |block, steps|
      steps = steps.as(Array(Block))
      label = needs(steps).join(" ").presence || "none"
      unless (gone = missing(root_for(needs(steps), options), needs(steps))).empty?
        unrunnable += 1
        puts "CAN'T RUN #{block.id} (#{block.short}, needs #{label}): missing #{gone.join(", ")}"
        next
      end
      puts "#{block.id} (#{block.short}, needs #{label}): running"
      failure = nil.as(String?)
      seconds = Time.measure { failure = run(block, steps, options) }.total_seconds.round(1)
      if failure
        failed += 1
        puts "FAIL #{block.id} (#{block.short}) after #{seconds} s\n  #{failure}"
        puts "  it needs a quiet machine: run it again when the load is low" if needs(steps).includes?("quiet")
      else
        puts "PASS #{block.id} (#{block.short}) in #{seconds} s"
      end
    end
    puts "#{selected.size - failed - unrunnable} passed, #{failed} failed, #{unrunnable} can't run here, of #{selected.size} blocks"
    failed > 0 ? 1 : (unrunnable > 0 ? 2 : 0)
  end
end

exit TryIt.main(ARGV)
