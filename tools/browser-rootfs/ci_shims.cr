# ci_shims: the commands `crystal run ci.cr -- --with-wasm32` and the blog's
# headless check need and this host lacks (node, wasm-ld, chromium-browser,
# and Crystal 1.18.2, whose LLVM has the WebAssembly target), run from an
# Alpine root file system: rootfs.cr's (make, below) or tools/wasm-root's. rootfs.cr stays as copied from
# ocx-console; this file is crystal-robots' own.
#
#   crystal build tools/browser-rootfs/ci_shims.cr -o ci_shims
#   ./ci_shims make [ROOTFS]   # rootfs.cr's make, then apk add PACKAGES by name
#   ./ci_shims link DIR        # copies itself to DIR/node, DIR/wasm-ld,
#                              # DIR/chromium-browser, DIR/crystal-wasm32 and
#                              # DIR/crystal, for each program ROOTFS holds
#   PATH=DIR:$PATH crystal run ci.cr -- --with-wasm32
#
# With DIR/crystal first on PATH, ci.cr itself runs inside the root, and so
# does everything it starts, so the root needs all of it (PACKAGES).
#
# Called by one of those names, it runs the matching program inside ROOTFS
# ($CI_SHIMS_ROOTFS, else $HOME/browser-rootfs) with bwrap. The host's /tmp,
# $HOME and current directory are bound at their own paths, so files pass both
# ways by the same names. Inside, each shim in DIR is covered by the program it
# stands for, so a shim path handed from one tool to another (the blog spec
# hands chromium-browser's path to node) names the real program there.
#
# crystal-wasm32 and crystal are both Alpine's Crystal (1.18.2 on Alpine
# 3.23), not the host's. With the crystal shim first on PATH, every Crystal
# step of ci.cr (specs, native and WASM builds) runs that one version, which
# ci.cr checks (CRYSTAL_VERSION).

require "./rootfs"

module CiShims
  # Chromium finds its helpers beside its own path, and Alpine's launcher
  # beside readlink -f $0, so neither can stand at the shim's path; make
  # writes this one-line exec of the real binary instead.
  CHROMIUM = "/usr/local/bin/ci-chromium"
  # Each name and the program it stands for inside.
  TARGETS = {
    "node"             => "/usr/bin/node",
    "wasm-ld"          => "/usr/bin/wasm-ld",
    "chromium-browser" => CHROMIUM,
    "crystal-wasm32"   => "/usr/bin/crystal",
    "crystal"          => "/usr/bin/crystal",
  }
  NAMES    = TARGETS.keys
  PACKAGES = %w[nodejs lld crystal shards git yaml-dev openssl-dev]

  def self.rootfs : Path
    if (given = ENV["CI_SHIMS_ROOTFS"]?) && !given.empty?
      Path[given].expand
    else
      Path[ENV["HOME"]] / "browser-rootfs"
    end
  end

  def self.shim(name : String, args : Array(String)) : Int32
    root = rootfs
    shim_dir = Path[Process.executable_path || abort("ci_shims: can't find my own path")].parent
    argv = ["bwrap",
            "--unshare-user", "--uid", "0", "--gid", "0",
            "--bind", root.to_s, "/",
            "--proc", "/proc", "--dev", "/dev",
            "--tmpfs", "/dev/shm",
            "--bind", "/tmp", "/tmp"]
    [ENV["HOME"], Dir.current].uniq.each { |dir| argv.concat(["--bind", dir, dir]) }
    NAMES.each do |n|
      target = root / TARGETS[n].lchop("/")
      argv.concat(["--ro-bind", target.to_s, (shim_dir / n).to_s]) if File.file?(shim_dir / n) && File.exists?(target)
    end
    argv.concat(["--setenv", "PATH", "/usr/sbin:/usr/bin:/sbin:/bin",
                 "--chdir", Dir.current, "--", TARGETS[name]] + args)
    Process.run(argv[0], argv[1..], input: STDIN, output: STDOUT, error: STDERR).exit_code
  end

  def self.main(args : Array(String)) : Int32
    name = File.basename(PROGRAM_NAME)
    return shim(name, args) if NAMES.includes?(name)
    case args.first?
    when "make"
      root = args[1]? ? Path[args[1]].expand : rootfs
      BrowserRootfs.make(root)
      BrowserRootfs.run!(BrowserRootfs.enter(root, ["apk", "add", "--no-cache"] + PACKAGES))
      FileUtils.mkdir_p(root / "usr/local/bin")
      File.write(root / CHROMIUM.lchop("/"), "#!/bin/sh\nexec /usr/lib/chromium/chromium \"$@\"\n")
      File.chmod(root / CHROMIUM.lchop("/"), 0o755)
      BrowserRootfs.run!(BrowserRootfs.enter(root, ["node", "--version"]))
      BrowserRootfs.run!(BrowserRootfs.enter(root, ["wasm-ld", "--version"]))
      BrowserRootfs.run!(BrowserRootfs.enter(root, ["crystal", "--version"]))
    when "link"
      dir = Path[args[1]? || abort("usage: ci_shims link DIR")].expand
      me = Process.executable_path || abort("ci_shims: can't find my own path")
      FileUtils.mkdir_p(dir)
      # Copies, not symlinks: bwrap covers a regular file, and each copy
      # finds its own directory as Process.executable_path. A name whose
      # program the root lacks gets no copy, so specs that look for it (the
      # browser specs, in tools/wasm-root's root) are pending, not failing.
      root = rootfs
      NAMES.each do |n|
        File.delete(dir / n) if File.exists?(dir / n) || File.symlink?(dir / n)
        next puts "#{n}: not in #{root}, no shim" unless File.exists?(root / TARGETS[n].lchop("/"))
        FileUtils.cp(me, dir / n)
        File.chmod(dir / n, 0o755)
      end
      puts "ci_shims: copies in #{dir} for each program #{root} holds"
    else
      abort("usage: ci_shims make [ROOTFS] | link DIR (then call DIR/node, DIR/wasm-ld, DIR/chromium-browser or DIR/crystal-wasm32)")
    end
    0
  end
end

exit CiShims.main(ARGV)
