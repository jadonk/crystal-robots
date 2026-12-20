# The wasm32-wasi libraries (https://github.com/lbguilherme/wasm-libs) that
# ci.cr links both WebAssembly modules against: one pinned release archive,
# checked by SHA-256 on every run and unpacked afresh from it (How we build
# §4), so nothing linked is older than the check. A file of its own, not
# part of ci.cr, so spec/wasm32_libs_spec.cr can run it offline.
require "http/client"
require "file_utils"
require "digest/sha256"

module Wasm32Libs
  VERSION = "0.0.3"
  # The release asset's SHA-256, so a re-uploaded asset under the same tag
  # fails here instead of changing what the modules link.
  SHA256 = "d3e5cb2c4e9127856fa2fb8f69f88e76cf02554c20b3c426ddb1c7f4c426f641"
  ASSET  = "wasm32-wasi-sysroot.tar.gz"

  # The name File.tempname("unpack", nil, dir: dest) gives install's unpack
  # folder: unpack-DATE-PID-RANDOM. Only folders named so are reported as
  # leftovers, so another file or folder in dest that starts with "unpack"
  # is never called deletable.
  UNPACK_NAME = /\Aunpack-\d{8}-\d+-[0-9a-z]+\z/

  def self.url(version : String) : String
    "https://github.com/lbguilherme/wasm-libs/releases/download/#{version}/#{ASSET}"
  end

  # GETs `url` into `dest`, following up to six redirects.
  def self.download(url : String, dest : String) : Nil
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

  # Makes `dest`/lib and `dest`/include from the pinned archive, on every
  # call. The archive stays in `dest`; it is fetched (to a .part file, kept
  # only if its SHA-256 matches) only when absent, and checked against the
  # pin each time. A kept archive that doesn't match is refused, not
  # replaced (§5). `fetch` is the download, given so specs can run offline.
  #
  # An unpack-* folder already in `dest` is one a killed run left, or
  # another run's in progress (a finished or failed run removes its own):
  # each is named in one line on `log` and left alone, since deleting it
  # quietly would hide that a run was killed (§5).
  def self.install(dest : String, version : String = VERSION, sha256 : String = SHA256,
                   fetch : Proc(String, String, Nil) = ->(from : String, to : String) { download(from, to) },
                   log : IO = STDOUT) : Nil
    FileUtils.mkdir_p(dest)
    Dir.children(dest).select { |name| name.matches?(UNPACK_NAME) && Dir.exists?(File.join(dest, name)) }.sort.each do |name|
      log.puts "wasm32-wasi-libs: #{File.join(dest, name)} is not this run's (an earlier run was stopped, or another is unpacking); it is not used, and can be deleted once no run is"
    end
    archive = File.join(dest, ASSET)
    unless File.exists?(archive)
      log.puts "Downloading wasm32-wasi-libs #{version} into #{dest}"
      partial = archive + ".part"
      fetch.call(url(version), partial)
      actual = Digest::SHA256.hexdigest(File.read(partial).to_slice)
      unless actual == sha256
        File.delete(partial)
        raise "#{url(version)}: sha256 #{actual}, pinned #{sha256}"
      end
      File.rename(partial, archive)
    end
    actual = Digest::SHA256.hexdigest(File.read(archive).to_slice)
    raise "#{archive}: sha256 #{actual}, pinned #{sha256}; delete it to download the pinned file again" unless actual == sha256
    # Unpacked beside the libraries, not under /tmp (memory, How we build §8),
    # so the final moves are renames on one file system.
    tmp_dir = File.tempname("unpack", nil, dir: dest)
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
    log.puts "wasm32-wasi-libs #{version}: #{archive} sha256 #{actual}, as pinned; unpacked into #{dest}"
  end
end
