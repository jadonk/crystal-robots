# Each package file's size, from a repository's APKINDEX (its S: field), so
# `wasm_root pin` can refuse a download that is cut short or padded, however
# the HTTP reply was framed (How we build §4, §5). Crystal's HTTP::Client
# hands over only Content-Length bytes of a longer body, and Fetch.get can't
# see that; the index says what the file's length should be. A file of its
# own so spec/wasm_root_apkindex_spec.cr can load it.
require "./fetch"

module WasmRoot
  module ApkIndex
    class Error < Exception
    end

    # "NAME-VERSION.apk" => size, for every package in an APKINDEX text: its
    # entries are blank-line-separated blocks of "X:value" lines, with P: the
    # name, V: the version and S: the package file's size in bytes.
    def self.parse(text : String) : Hash(String, Int64)
      sizes = {} of String => Int64
      text.split(/\n\n+/).each do |block|
        fields = {} of Char => String
        block.each_line do |line|
          next unless line.size >= 2 && line[1] == ':'
          key = line[0]
          # A field given twice could carry two sizes: refused, not overwritten.
          raise Error.new("APKINDEX: field #{key}: given twice in one entry (#{fields[key]}, #{line[2..]})") if fields.has_key?(key) && "PVS".includes?(key)
          fields[key] = line[2..]
        end
        name, version, size = fields['P']?, fields['V']?, fields['S']?
        next unless name || version || size
        # An entry naming a package needs all three, each with a value.
        unless name && version && size && !name.empty? && !version.empty? && !size.empty?
          raise Error.new("APKINDEX: an entry lacks P:, V: or S: (P:#{name} V:#{version} S:#{size})")
        end
        file = "#{name}-#{version}.apk"
        raise Error.new("APKINDEX: #{file} is listed twice") if sizes.has_key?(file)
        bytes = size.to_i64?
        # A package file is never empty: S:0 would let an empty download be pinned.
        raise Error.new("APKINDEX: #{name} #{version}: S:#{size} is not a size") unless bytes && bytes > 0
        sizes[file] = bytes
      end
      sizes
    end

    # The sizes in the APKINDEX.tar.gz at `url` (fetched with Fetch.get, the
    # APKINDEX member read out with tar). `verify` checks the archive's
    # signature first and raises if it fails (pin runs `apk verify` against
    # the keys in the pinned minirootfs), so a forged index's sizes are never
    # read. A damaged archive fails there or in tar. Errors don't name `url`:
    # the caller does, once.
    def self.load(url : String, verify : Proc(Bytes, Nil)) : Hash(String, Int64)
      archive = Fetch.get(url) || raise Error.new("not found (404)")
      verify.call(archive)
      text = IO::Memory.new
      error = IO::Memory.new
      status = Process.run("tar", ["-xzOf", "-", "APKINDEX"], input: IO::Memory.new(archive), output: text, error: error)
      raise Error.new("tar: #{error.to_s.strip} (exit #{status})") unless status.success?
      sizes = parse(text.to_s)
      raise Error.new("no packages in its APKINDEX") if sizes.empty?
      sizes
    end

    # `file` from `url` (Fetch.get), checked against `sizes`; nil when the
    # server answers 404. This is the download pin pins: anything else that
    # is wrong raises.
    def self.fetch_checked(url : String, file : String, sizes : Hash(String, Int64)) : Bytes?
      bytes = Fetch.get(url) || return nil
      check(file, bytes, sizes)
      bytes
    end

    # The `apk verify` command for an index at `file` inside the root. A
    # cross-architecture pin (target seeded at /mnt/target from its own pinned
    # minirootfs) checks against the target's keys, since Alpine signs each
    # architecture's indexes with its own keys; a native pin uses the root's.
    def self.verify_command(file : String, cross : Bool) : Array(String)
      keys = cross ? ["--keys-dir", "/mnt/target/etc/apk/keys"] : [] of String
      ["apk"] + keys + ["verify", file]
    end

    # Raises unless `bytes` is as long as the index says `file` is.
    def self.check(file : String, bytes : Bytes, sizes : Hash(String, Int64)) : Nil
      size = sizes[file]? || raise Error.new("#{file}: not in APKINDEX")
      raise Error.new("#{file}: got #{bytes.size} bytes, APKINDEX says #{size}") unless bytes.size == size
    end
  end
end
