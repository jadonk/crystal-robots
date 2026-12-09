# try_it: keeps the blog's "Try it" blocks true. For each block in
# site/blog/index.html it clones the project at the block's commit, runs the
# block's commands as written, and compares what they print with the block's
# "What you'll see", allowing differences only where the page marks them
# (tools/try_it/blocks.cr describes the marks).
#
#   crystal run tools/try_it/try_it.cr -- --list
#   crystal run tools/try_it/try_it.cr -- [--only ID]... [--keep]
#
# Not part of ci.cr: a full run takes hours. spec/try_it_blocks_spec.cr, which
# ci.cr runs, only checks that every block parses and its marks are well formed.
#
# Each block runs with /bin/sh inside an Alpine root under bwrap, the way
# tools/browser-rootfs/ci_shims.cr runs its programs, with nice -n 19 and
# ionice -c3. The clone, its HOME and its /tmp live in WORK/ID and are removed
# afterwards (--keep leaves them); the merged output stays in WORK/logs/ID.log.
#
#   TRY_IT_REPO          what to clone (default the GitHub repository the blog
#                        links; on x86-1, /workspace/cr.git)
#   TRY_IT_ROOT          root for blocks without browser (default
#                        $HOME/wasm-root, tools/wasm-root's pinned Alpine root)
#   TRY_IT_BROWSER_ROOT  root for data-needs="browser" (default
#                        $HOME/browser-rootfs; it must also hold git, crystal,
#                        shards and node, as `ci_shims make` installs)
#   TRY_IT_WORK          where clones and logs go (default $HOME/try-it-work;
#                        never /tmp, which may be RAM)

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

  def self.env(name : String, default : String) : String
    (value = ENV[name]?) && !value.empty? ? value : default
  end

  def self.home : String
    ENV["HOME"]? || abort("try_it: HOME is not set")
  end

  # What a root must hold for NEEDS, as missing paths.
  def self.missing(root : Path, needs : Array(String)) : Array(String)
    wanted = %w[bin/sh usr/bin/git usr/bin/crystal usr/bin/shards usr/bin/node]
    wanted << "usr/bin/chromium-browser" if needs.includes?("browser")
    wanted << "usr/bin/curl" if needs.includes?("curl")
    wanted.reject { |path| File.exists?(root / path) }.map { |path| (root / path).to_s }
  end

  def self.root_for(needs : Array(String)) : Path
    if needs.includes?("browser")
      Path[env("TRY_IT_BROWSER_ROOT", "#{home}/browser-rootfs")].expand
    else
      Path[env("TRY_IT_ROOT", "#{home}/wasm-root")].expand
    end
  end

  # Runs ARGV with a pseudo-terminal as its stdout and stderr, as a reader's
  # terminal is (shards, for one, prints "I: " before each line only when it
  # isn't), copying what it prints to LOG.
  def self.on_terminal(argv : Array(String), log : IO) : Nil
    master = LibPty.posix_openpt(LibC::O_RDWR | LibPty::O_NOCTTY)
    raise RuntimeError.from_errno("posix_openpt") if master < 0
    raise RuntimeError.from_errno("grantpt") unless LibPty.grantpt(master) == 0
    raise RuntimeError.from_errno("unlockpt") unless LibPty.unlockpt(master) == 0
    slave = LibC.open(LibPty.ptsname(master), LibC::O_RDWR | LibPty::O_NOCTTY | LibC::O_CLOEXEC)
    raise RuntimeError.from_errno("open pty") if slave < 0
    reader = IO::FileDescriptor.new(master)
    writer = IO::FileDescriptor.new(slave)
    done = Channel(Nil).new
    spawn do
      buffer = Bytes.new(4096)
      begin
        while (n = reader.read(buffer)) > 0
          log.write(buffer[0, n])
        end
      rescue IO::Error
        # EIO: every writer has closed the terminal.
      end
      done.send(nil)
    end
    Process.run(argv[0], argv[1..], input: Process::Redirect::Close, output: writer, error: writer)
    writer.close
    done.receive
    reader.close
  end

  # BLOCK and the blocks it continues from (data-after), earliest first.
  def self.chain(block : Block, blocks : Array(Block)) : Array(Block)
    steps = [block]
    while (after = steps.first.after)
      steps.unshift(blocks.find { |b| b.id == after } || abort("try_it: #{steps.first.id} continues from unknown #{after}"))
    end
    steps
  end

  # The line printed between the earlier blocks' output and this block's.
  def self.marker(block : Block) : String
    "===== try_it: #{block.id} starts here ====="
  end

  # What STEPS need together: a block needs what the blocks it continues
  # from need.
  def self.needs(steps : Array(Block)) : Array(String)
    steps.flat_map(&.needs).uniq
  end

  # Runs STEPS (earlier blocks, then BLOCK) in one shell in a fresh clone;
  # nil when BLOCK's output matches, else why not.
  def self.run(block : Block, steps : Array(Block), work : Path, keep : Bool) : String?
    root = root_for(needs(steps))
    dir = work / block.id
    FileUtils.rm_rf(dir)
    clone = dir / "crystal-robots"
    FileUtils.mkdir_p([dir / "home", dir / "tmp", work / "logs"])
    log_path = work / "logs" / "#{block.id}.log"
    begin
      repo = env("TRY_IT_REPO", "https://github.com/jadonk/crystal-robots.git")
      git = Process.run("git", ["clone", "-q", repo, clone.to_s], output: STDOUT, error: STDERR)
      return "git clone #{repo} failed" unless git.success?
      git = Process.run("git", ["-C", clone.to_s, "checkout", "-q", steps.first.commit], output: STDOUT, error: STDERR)
      return "git checkout #{steps.first.commit} failed" unless git.success?
      script = dir / "commands.sh"
      File.write(script, steps.join { |step| "echo '#{marker(step)}'\n#{step.commands}\n" })
      argv = [] of String
      argv.concat(["nice", "-n", "19"]) if Process.find_executable("nice")
      argv.concat(["ionice", "-c3"]) if Process.find_executable("ionice")
      argv.concat(["bwrap", "--unshare-user", "--uid", "0", "--gid", "0",
                   "--bind", root.to_s, "/",
                   "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/dev/shm",
                   "--bind", (dir / "tmp").to_s, "/tmp",
                   "--bind", dir.to_s, dir.to_s,
                   "--clearenv",
                   "--setenv", "HOME", (dir / "home").to_s,
                   "--setenv", "PATH", "/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                   "--chdir", clone.to_s,
                   "--", "/bin/sh", script.to_s])
      File.open(log_path, "w") { |log| on_terminal(argv, log) }
      real = normalize(File.read(log_path))
      start = real.rindex(marker(block)) || return "the commands never started (see #{log_path})"
      if (difference = compare(block.output, real[(start + 1)..]))
        "#{difference}\n  (real lines count from the block's first command)\n  whole output: #{log_path}"
      end
    ensure
      FileUtils.rm_rf(dir) unless keep
    end
  end

  def self.main(args : Array(String)) : Int32
    only = [] of String
    list = false
    keep = false
    i = 0
    while i < args.size
      case args[i]
      when "--only" then only << (args[i += 1]? || abort("--only needs a block ID (see --list)"))
      when "--list" then list = true
      when "--keep" then keep = true
      else               abort("usage: try_it [--only ID]... [--list] [--keep]")
      end
      i += 1
    end

    blocks = parse(File.read(PAGE))
    unknown = only - blocks.map(&.id)
    abort("try_it: no block #{unknown.join(", ")} (see --list)") unless unknown.empty?
    selected = only.empty? ? blocks : blocks.select { |b| only.includes?(b.id) }

    if list
      selected.each do |b|
        varies = b.output.sum(&.pieces.count(&.is_a?(Vary)))
        label = b.problems.empty? ? needs(chain(b, blocks)).join(" ").presence || "none" : b.needs_label
        puts "#{b.id.ljust(44)} #{b.short}  needs #{label.ljust(12)} #{varies} vary  line #{b.line_number}#{b.after ? "  after #{b.after}" : ""}"
        b.problems.each { |problem| puts "  problem: #{problem}" }
      end
      return 0
    end

    broken = selected.reject(&.problems.empty?)
    unless broken.empty?
      broken.each { |b| STDERR.puts "#{b.id}: #{b.problems.join("; ")}" }
      return 1
    end

    work = Path[env("TRY_IT_WORK", "#{home}/try-it-work")].expand
    failed = 0
    unrunnable = 0
    selected.each do |block|
      steps = chain(block, blocks)
      label = needs(steps).join(" ").presence || "none"
      unless (gone = missing(root_for(needs(steps)), needs(steps))).empty?
        unrunnable += 1
        puts "CAN'T RUN #{block.id} (#{block.short}, needs #{label}): missing #{gone.join(", ")}"
        next
      end
      puts "#{block.id} (#{block.short}, needs #{label}): running"
      failure = nil.as(String?)
      seconds = Time.measure { failure = run(block, steps, work, keep) }.total_seconds.round(1)
      if failure
        failed += 1
        puts "FAIL #{block.id} (#{block.short}) after #{seconds} s\n  #{failure}"
      else
        puts "PASS #{block.id} (#{block.short}) in #{seconds} s"
      end
    end
    puts "#{selected.size - failed - unrunnable} passed, #{failed} failed, #{unrunnable} can't run here, of #{selected.size} blocks"
    # 1: a block's output is wrong; 2: all that ran passed, some couldn't run.
    failed > 0 ? 1 : (unrunnable > 0 ? 2 : 0)
  end
end

exit TryIt.main(ARGV)
