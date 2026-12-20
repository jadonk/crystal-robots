# wasm_root: the pinned Alpine root that `crystal run ci.cr -- build-wasm`
# builds in (patterns/stage-wasm.md). crystal-robots' own: written from public
# facts (Alpine's minirootfs and package files, and their SHA-256s), not
# copied from another repository.
#
#   crystal build tools/wasm-root/wasm_root.cr -o wasm_root
#   ./wasm_root make ROOT   # ROOT absent: the minirootfs, then every package
#                           # in toolchain-x86_64.txt, each checked by SHA-256
#   ./wasm_root pin ROOT    # ROOT absent: rewrites toolchain-x86_64.txt for
#                           # PACKAGES, from what Alpine serves today
#   ./wasm_root make ROOT --reader        # the reader root, from
#   ./wasm_root pin ROOT [ARCH] --reader  # toolchain-reader-ARCH.txt
#   ./wasm_root make ROOT [--file-limit MiB]  # after make, name any file within
#                           # HEADROOM_MIB of the patterns' file limit (320)
#
# The reader root (--reader) is the toolchain root plus READER: curl (the
# wasmer installer that the blog's A.3 and the CI command's --with-wasmer run
# downloads with it), Chromium with a font (the blog's headless browser
# checks), and fossil (spec/host_sql_fossil_spec.cr runs the app's
# saved-robots query through it). patterns/gate.md runs the gate in it and tools/try_it runs the
# blog's Try it blocks in it; releases build in the toolchain root
# (patterns/stage-wasm.md), so that root and its pin lists stay as they are.
# Its pin list is apk's own plan for PACKAGES + READER, not the toolchain
# list with lines added: Chromium needs ICU's full data, so apk installs
# icu-data-full where the toolchain root has icu-data-en (the full data is a
# superset). Every other toolchain pin is in the reader list unchanged.
#
# The minirootfs is checked as a whole against MINIROOTFS_SHA256 before it
# is extracted; its own packages are covered by that digest, not pinned one
# by one. Beyond it, make installs nothing by name. It downloads each pinned
# file, refuses any whose SHA-256 differs, and hands apk exactly those files
# with no repositories, so apk can't fetch anything else, then checks that
# every one of PACKAGES is installed. Alpine keeps only the newest
# build of each package in a branch, so a pinned file can disappear; make
# then fails naming it, and `pin` writes the new list for review.
#
# The root holds Alpine's Crystal (whose LLVM has the WebAssembly target;
# ci.cr's CRYSTAL_VERSION says why it is the one Crystal every step runs),
# shards, lld (wasm-ld), node (the wasm32 specs drive the CGI module through
# it), git (the blog spec), the headers of libyaml (the specs require "yaml")
# and OpenSSL (ci.cr requires "http/client"), and
# the static libraries the native release links. tools/browser-rootfs/
# ci_shims.cr runs crystal, node, wasm-ld and crystal-wasm32 from it, and
# chromium-browser from the reader root (ci_shims link DIR --root ROOT), so
# ci.cr and everything it starts run inside it.

require "../browser-rootfs/rootfs"
require "../browser-rootfs/ci_chromium"
require "./fetch"
require "./apkindex"
require "./reuse"

module WasmRoot
  PACKAGES = %w[crystal shards lld nodejs git yaml-dev openssl-dev] + BrowserRootfs::STATIC
  # What the reader root adds to PACKAGES (see the header).
  READER = %w[curl chromium font-dejavu fossil]

  def self.packages(reader : Bool) : Array(String)
    reader ? PACKAGES + READER : PACKAGES
  end

  # The architecture this program was built for. make builds a root it can
  # enter, so for this host.
  HOST = {{ flag?(:aarch64) ? "aarch64" : "x86_64" }}
  # Each architecture's minirootfs (BrowserRootfs::ALPINE_VERSION), with the
  # SHA-256 Alpine published for it.
  MINIROOTFS_SHA256 = {
    "x86_64"  => "b50bf42e519420ca2be48dd0efa22aa087c708d0602b67d413406533bef9dab5",
    "aarch64" => "0a6c278a906bb7dc1c14f3dae426b4494280cdc421697977459bd37f91287d09",
  }
  MIRROR       = "https://dl-cdn.alpinelinux.org/alpine/#{BrowserRootfs::ALPINE_BRANCH}"
  REPOSITORIES = %w[main community]

  def self.pins_path(arch : String, reader = false) : Path
    Path[__DIR__] / (reader ? "toolchain-reader-#{arch}.txt" : "toolchain-#{arch}.txt")
  end

  def self.minirootfs_url(arch : String) : String
    "#{MIRROR}/releases/#{arch}/alpine-minirootfs-#{BrowserRootfs::ALPINE_VERSION}-#{arch}.tar.gz"
  end

  # One line of a pin list: "SHA256  REPOSITORY/FILE.apk".
  record Pin, sha256 : String, path : String, arch : String do
    def url : String
      "#{MIRROR}/#{path.split('/').first}/#{arch}/#{file}"
    end

    def file : String
      path.split('/').last
    end
  end

  def self.pins(arch : String, reader = false) : Array(Pin)
    File.read_lines(pins_path(arch, reader)).reject { |line| line.blank? || line.starts_with?('#') }.map do |line|
      sha256, path = line.split(2).map(&.strip)
      Pin.new(sha256, path, arch)
    end
  end

  # A fresh root: the minirootfs, checked against MINIROOTFS_SHA256 before
  # anything is extracted. Its own packages (musl, busybox, apk-tools, the
  # SSL libraries and a few more) are covered by that digest as a whole, not
  # one by one.
  def self.seed(root : Path, arch : String = HOST) : Nil
    abort "#{root} exists: make and pin start from an absent root" if File.exists?(root)
    pinned = MINIROOTFS_SHA256[arch]? || abort "no pinned minirootfs for #{arch} (#{MINIROOTFS_SHA256.keys.join(", ")})"
    url = minirootfs_url(arch)
    bytes = begin
      download(url)
    rescue error
      abort "#{url}: #{error.message}"
    end
    actual = Digest::SHA256.hexdigest(bytes)
    abort "#{url}: sha256 #{actual}, not the pinned #{pinned}" unless actual == pinned
    tarball = root.parent / File.basename(url)
    File.write(tarball, bytes)
    FileUtils.mkdir_p(root)
    BrowserRootfs.run!(["tar", "-xzf", tarball.to_s, "-C", root.to_s])
    BrowserRootfs.write_resolv_conf(root)
    puts "seed: #{File.basename(url)} sha256 #{actual}, as pinned"
  end

  # `url`'s whole body through Fetch (fetch.cr): no automatic retries, a 60-second
  # silence limit, and the length checked, so a mirror that goes quiet or
  # cuts a file off fails the stage or gate run with a message instead of
  # hanging it. A 404 raises too: a pinned file must be there.
  def self.download(url : String) : Bytes
    Fetch.get(url) || raise Fetch::Error.new("not found (404)")
  end

  def self.make(root : Path, reader = false, file_limit_mib : Int32? = nil) : Nil
    seed(root)
    pins = pins(HOST, reader)
    inbox = root / "var/cache/pinned"
    FileUtils.mkdir_p(inbox)
    pins.each do |pin|
      bytes = begin
        download(pin.url)
      rescue error
        abort "#{pin.path}: #{error.message}; Alpine may have replaced it (run `wasm_root pin` for a new list)"
      end
      actual = Digest::SHA256.hexdigest(bytes)
      abort "#{pin.path}: sha256 #{actual}, not the pinned #{pin.sha256}" unless actual == pin.sha256
      File.write(inbox / pin.file, bytes)
    end
    files = pins.map { |pin| "/var/cache/pinned/#{pin.file}" }
    # --force-non-repository: apk otherwise refuses files from no repository,
    # since they'd be lost on reboot; this root is made for a build and never
    # booted.
    BrowserRootfs.run!(BrowserRootfs.enter(root, ["apk", "add", "--no-network", "--no-cache",
                                                  "--repositories-file", "/dev/null",
                                                  "--force-non-repository"] + files))
    FileUtils.rm_rf(inbox)
    # Every package the root promises, so a row dropped from the pin list fails here
    # rather than as a missing library at link time.
    BrowserRootfs.run!(BrowserRootfs.enter(root, ["apk", "info", "-e"] + packages(reader)))
    BrowserRootfs.run!(BrowserRootfs.enter(root, ["crystal", "--version"]))
    BrowserRootfs.run!(BrowserRootfs.enter(root, ["wasm-ld", "--version"]))
    BrowserRootfs.run!(BrowserRootfs.enter(root, ["node", "--version"]))
    if reader
      BrowserRootfs.run!(BrowserRootfs.enter(root, ["curl", "--version"]))
      # The launcher ci_shims' chromium-browser shim runs (ci_chromium.cr),
      # checked by running it, so link gives the reader root that shim.
      CiChromium.write(root)
      BrowserRootfs.run!(BrowserRootfs.enter(root, [CiChromium::PATH, "--version"]))
    end
    puts "wasm_root: #{pins.size} pinned packages in #{root}"
    headroom(root, file_limit_mib)
  end

  # The largest file a run may write, in MiB: it must match limits.file_size
  # in patterns/gate.md, patterns/stage-wasm.md and patterns/try-it.md
  # (320M), which make a run that writes a bigger file fail. 320, not 256:
  # the reader root's Chromium binary is 255.3 MiB on x86_64 (238.4 on
  # aarch64), which 256 left 0.7 MiB from failing.
  FILE_LIMIT_MIB = 320
  # How close to that limit a file may come before make warns.
  HEADROOM_MIB = 8

  # Warns, without failing, about every regular file in ROOT within
  # HEADROOM_MIB of the limit (FILE_LIMIT_MIB, or --file-limit's), so a
  # package bump that nears it is seen before it breaks the runs. Sizes are
  # printed to a tenth of a MiB, and the room left is rounded down.
  def self.headroom(root : Path, given_mib : Int32?) : Nil
    limit_mib = given_mib || FILE_LIMIT_MIB
    limit = given_mib ? "the --file-limit of #{limit_mib} MiB" : "the #{limit_mib} MiB file limit the patterns set"
    each_file(root) do |path, bytes|
      size = bytes / (1024.0 * 1024)
      left = limit_mib - size
      next if left > HEADROOM_MIB
      room = left >= 0 ? "#{(left * 10).floor / 10} MiB under" : "over by #{(-left * 10).ceil / 10} MiB"
      puts "wasm_root: #{path.relative_to(root)}: #{size.round(1)} MiB, #{room} #{limit}"
    end
  end

  # Every regular file under DIR with its size in bytes, walking folders one
  # by one (no glob, so the root's name can hold any characters) and never
  # following a symlink. A folder it can't read is named and skipped: this
  # scan only warns, so it never fails a make that succeeded.
  def self.each_file(dir : Path, &block : Path, Int64 ->) : Nil
    children = begin
      Dir.children(dir)
    rescue error : File::Error
      STDERR.puts "wasm_root: #{dir}: not scanned for the file limit (#{error.message})"
      return
    end
    children.each do |name|
      path = dir / name
      info = File.info?(path, follow_symlinks: false) || next
      if info.directory?
        each_file(path, &block)
      elsif info.file?
        block.call(path, info.size)
      end
    end
  end

  # Asks apk, in a fresh root, what PACKAGES install today on `arch`, then
  # fetches each file and writes its line to toolchain-ARCH.txt, for review
  # as a diff. For another architecture, the target's minirootfs is
  # extracted inside this host's root and this host's apk resolves against
  # it (--root, --arch), so nothing of the target's is run. The root is left
  # for inspection.
  # Raises unless `apk verify`, run inside `root`, accepts `archive`'s
  # signature: apk checks it against /etc/apk/keys (the target's, for a
  # cross-architecture pin), which came with a minirootfs checked against
  # MINIROOTFS_SHA256. The archive goes
  # under /var/cache (the root's /tmp is a fresh tmpfs inside) and is removed.
  def self.verify_signed(root : Path, archive : Bytes, arch : String) : Nil
    inside = "/var/cache/apkindex-to-verify.tar.gz"
    file = root / inside.lchop("/")
    begin
      File.write(file, archive)
      argv = BrowserRootfs.enter(root, ApkIndex.verify_command(inside, cross: arch != HOST))
      said = IO::Memory.new
      status = Process.run(argv[0], argv[1..], output: said, error: said)
      raise ApkIndex::Error.new("apk verify: #{said.to_s.strip} (exit #{status})") unless status.success?
    ensure
      File.delete?(file)
    end
  end

  def self.pin(root : Path, arch : String = HOST, reader = false) : Nil
    seed(root)
    apk = ["apk", "add", "--simulate", "--no-cache"]
    unless arch == HOST
      seed(root / "mnt/target", arch)
      apk = ["apk", "--root", "/mnt/target", "--arch", arch, "add", "--simulate", "--no-cache"]
    end
    simulated = IO::Memory.new
    argv = BrowserRootfs.enter(root, apk + packages(reader))
    status = Process.run(argv[0], argv[1..], output: simulated, error: STDERR)
    abort "apk add --simulate exited #{status.exit_code}" unless status.success?
    # Every step of apk's plan becomes a pin: what it installs, and what it
    # upgrades, downgrades or replaces in the minirootfs (musl and zlib are
    # older there than the toolchain needs). Any other kind of step stops
    # here, named, rather than being left out of the list.
    steps = simulated.to_s.lines.select(&.matches?(/^\(\s*\d+\/\d+\) /))
    # A file already pinned keeps its line: it was fetched, sized against its
    # index and hashed when it was pinned, and `make` checks it again. Only
    # files new to the plan are fetched, so adding a package downloads that
    # package and what it needs, not the whole list again. Versions Alpine
    # has moved are new files, so they are fetched and show in the diff.
    path = pins_path(arch, reader)
    kept = Reuse.kept((File.exists?(path) ? File.read_lines(path) : [] of String), REPOSITORIES)
    fetched = 0
    # Each repository's index, for the size of every file pin downloads
    # (ApkIndex, apkindex.cr): a cut or padded download is refused, not pinned.
    indexes = REPOSITORIES.to_h do |repository|
      url = "#{MIRROR}/#{repository}/#{arch}/APKINDEX.tar.gz"
      sizes = begin
        ApkIndex.load(url, ->(archive : Bytes) { verify_signed(root, archive, arch) })
      rescue error
        abort "wasm_root pin: #{url}: #{error.message}"
      end
      {repository, sizes}
    end
    lines = steps.map do |step|
      file = if match = step.match(/\) Installing (\S+) \((\S+)\)/)
               "#{match[1]}-#{match[2]}.apk"
             elsif match = step.match(/\) (?:Upgrading|Downgrading|Replacing) (\S+) \(\S+ -> (\S+)\)/)
               "#{match[1]}-#{match[2]}.apk"
             else
               abort "apk plans a step wasm_root can't pin: #{step.strip}"
             end
      # Kept only as Reuse.line allows (reuse.cr); otherwise fetched as new.
      if (line = Reuse.line(file, kept, indexes))
        next line
      end
      fetched += 1
      # The file must come from exactly one repository; the same name with
      # different bytes in two would leave the pin ambiguous.
      found = REPOSITORIES.compact_map do |repository|
        url = "#{MIRROR}/#{repository}/#{arch}/#{file}"
        bytes = begin
          ApkIndex.fetch_checked(url, file, indexes[repository])
        rescue error
          abort "wasm_root pin: #{url}: #{error.message}"
        end
        "#{Digest::SHA256.hexdigest(bytes)}  #{repository}/#{file}" if bytes
      end
      abort "#{file} is in neither #{REPOSITORIES.join(" nor ")} for #{arch}" if found.empty?
      abort "#{file} is in more than one repository: #{found.join(", ")}" if found.size > 1
      found.first
    end
    header = "# wasm_root pin#{reader ? " --reader" : ""}, Alpine #{BrowserRootfs::ALPINE_BRANCH} #{arch}: #{packages(reader).join(" ")}"
    File.write(path, ([header] + lines.sort_by { |line| line.split(2).last }).join("\n") + "\n")
    puts "wasm_root: #{lines.size} pins written to #{path} (#{fetched} fetched, #{lines.size - fetched} kept)"
  end

  USAGE = "usage: wasm_root make ROOT [--reader] [--file-limit MiB] | pin ROOT [ARCH] [--reader]"

  def self.main(args : Array(String)) : Int32
    # --file-limit MiB, for make only, once: the patterns' limits.file_size
    # (FILE_LIMIT_MIB). Read before --reader is taken out, so a missing
    # value can't borrow the next option.
    file_limit = nil
    if (at = args.index("--file-limit"))
      abort("--file-limit goes with make, once\n#{USAGE}") unless args.first? == "make" && args.count("--file-limit") == 1
      file_limit = args[at + 1]?.try(&.to_i?).try { |n| n if n > HEADROOM_MIB } || abort("--file-limit needs a whole number of MiB above #{HEADROOM_MIB}\n#{USAGE}")
      args = args[0, at] + args[(at + 2)..]
    end
    reader = args.includes?("--reader")
    args = args - ["--reader"]
    root = args[1]? ? Path[args[1]].expand : abort(USAGE)
    case args.first?
    when "make" then make(root, reader, file_limit)
    when "pin"  then pin(root, args[2]? || HOST, reader)
    else             abort(USAGE)
    end
    0
  end
end

exit WasmRoot.main(ARGV)
