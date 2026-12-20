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
          fields[line[0]] = line[2..] if line.size > 2 && line[1] == ':'
        end
        name, version, size = fields['P']?, fields['V']?, fields['S']?
        next unless name && version && size
        sizes["#{name}-#{version}.apk"] = size.to_i64? || raise Error.new("APKINDEX: #{name} #{version}: S:#{size} is not a size")
      end
      sizes
    end

    # The sizes in the APKINDEX.tar.gz at `url` (fetched with Fetch.get, the
    # APKINDEX member read out with tar). A damaged archive fails in tar or
    # gzip, whose check catches a cut file.
    def self.load(url : String) : Hash(String, Int64)
      archive = Fetch.get(url) || raise Error.new("#{url}: not found (404)")
      text = IO::Memory.new
      error = IO::Memory.new
      status = Process.run("tar", ["-xzOf", "-", "APKINDEX"], input: IO::Memory.new(archive), output: text, error: error)
      raise Error.new("#{url}: tar: #{error.to_s.strip} (exit #{status})") unless status.success?
      sizes = parse(text.to_s)
      raise Error.new("#{url}: no packages in its APKINDEX") if sizes.empty?
      sizes
    end

    # Raises unless `bytes` is as long as the index says `file` is.
    def self.check(file : String, bytes : Bytes, sizes : Hash(String, Int64)) : Nil
      size = sizes[file]? || raise Error.new("#{file}: not in APKINDEX")
      raise Error.new("#{file}: got #{bytes.size} bytes, APKINDEX says #{size}") unless bytes.size == size
    end
  end
end
