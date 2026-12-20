require "spec"
require "file_utils"
require "socket"
require "../tools/wasm32-libs/wasm32_libs"

# A stand-in release archive, made with tar like the real one: its
# wasm32-wasi-sysroot/ holds lib/wasm32-wasi/libc.a and include/.
private def fake_archive(dir : String) : {String, String}
  tree = File.join(dir, "src", "wasm32-wasi-sysroot")
  FileUtils.mkdir_p(File.join(tree, "lib", "wasm32-wasi"))
  FileUtils.mkdir_p(File.join(tree, "include"))
  File.write(File.join(tree, "lib", "wasm32-wasi", "libc.a"), "the real libc")
  archive = File.join(dir, "release.tar.gz")
  Process.run("tar", ["-czf", archive, "-C", File.join(dir, "src"), "wasm32-wasi-sysroot"]).success?.should be_true
  {archive, Digest::SHA256.hexdigest(File.read(archive).to_slice)}
end

private def with_dir(&)
  dir = File.tempname("wasm32-libs", nil)
  Dir.mkdir(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Wasm32Libs do
  it "downloads the pinned archive once, then checks it and unpacks afresh on every run" do
    with_dir do |dir|
      archive, sum = fake_archive(dir)
      fetches = 0
      fetch = ->(_url : String, to : String) { fetches += 1; FileUtils.cp(archive, to); nil }
      dest = File.join(dir, "libs")
      libc = File.join(dest, "lib", "wasm32-wasi", "libc.a")
      Wasm32Libs.install(dest, sha256: sum, fetch: fetch)
      File.read(libc).should eq("the real libc")
      # A changed library is replaced from the checked archive, with no new download.
      File.write(libc, "stale")
      Wasm32Libs.install(dest, sha256: sum, fetch: fetch)
      File.read(libc).should eq("the real libc")
      fetches.should eq(1)
    end
  end

  it "refuses a kept archive that doesn't match the pin, and keeps it" do
    with_dir do |dir|
      archive, sum = fake_archive(dir)
      fetch = ->(_url : String, to : String) { FileUtils.cp(archive, to); nil }
      dest = File.join(dir, "libs")
      Wasm32Libs.install(dest, sha256: sum, fetch: fetch)
      kept = File.join(dest, Wasm32Libs::ASSET)
      File.open(kept, "a", &.print("x"))
      error = expect_raises(Exception) { Wasm32Libs.install(dest, sha256: sum, fetch: fetch) }
      error.message.not_nil!.should contain("pinned #{sum}; delete it to download the pinned file again")
      File.exists?(kept).should be_true
    end
  end

  it "refuses a download that doesn't match the pin, keeping nothing of it" do
    with_dir do |dir|
      fetch = ->(_url : String, to : String) { File.write(to, "not the release"); nil }
      dest = File.join(dir, "libs")
      error = expect_raises(Exception) { Wasm32Libs.install(dest, sha256: "0" * 64, fetch: fetch) }
      error.message.not_nil!.should contain("pinned #{"0" * 64}")
      Dir.children(dest).should be_empty
    end
  end

  it "pins release 0.0.3 by its SHA-256" do
    Wasm32Libs::VERSION.should eq("0.0.3")
    Wasm32Libs::SHA256.should eq("d3e5cb2c4e9127856fa2fb8f69f88e76cf02554c20b3c426ddb1c7f4c426f641")
  end
end

describe "Wasm32Libs.install's unpack folder" do
  it "is beside the libraries, not in the temporary folder, and is gone afterwards" do
    with_dir do |dir|
      archive, sum = fake_archive(dir)
      fetch = ->(_url : String, to : String) { FileUtils.cp(archive, to); nil }
      dest = File.join(dir, "libs")
      saved = ENV["TMPDIR"]?
      ENV["TMPDIR"] = File.join(dir, "no-such-folder") # where File.tempname would put it
      begin
        Wasm32Libs.install(dest, sha256: sum, fetch: fetch)
      ensure
        saved ? (ENV["TMPDIR"] = saved) : ENV.delete("TMPDIR")
      end
      Dir.exists?(File.join(dir, "no-such-folder")).should be_false
      Dir.children(dest).sort.should eq(["include", "lib", Wasm32Libs::ASSET])
    end
  end
end

describe "Wasm32Libs.install and a leftover unpack folder" do
  it "names it in one line and leaves it, rather than deleting it quietly" do
    with_dir do |dir|
      archive, sum = fake_archive(dir)
      fetch = ->(_url : String, to : String) { FileUtils.cp(archive, to); nil }
      dest = File.join(dir, "libs")
      leftover = File.join(dest, "unpack-20261219-4242-1x2y3z")
      FileUtils.mkdir_p(File.join(leftover, "wasm32-wasi-sysroot"))
      # Names that only start with "unpack" aren't install's, and aren't named.
      File.write(File.join(dest, "unpack-notes.txt"), "mine")
      Dir.mkdir(File.join(dest, "unpack-old"))
      log = IO::Memory.new
      Wasm32Libs.install(dest, sha256: sum, fetch: fetch, log: log)
      log.to_s.lines.count(&.includes?(leftover)).should eq(1)
      log.to_s.should_not contain("unpack-notes.txt")
      log.to_s.should_not contain("unpack-old")
      File.read(File.join(dest, "unpack-notes.txt")).should eq("mine")
      Dir.exists?(leftover).should be_true
      File.read(File.join(dest, "lib", "wasm32-wasi", "libc.a")).should eq("the real libc")
    end
  end
end

describe "Wasm32Libs.download" do
  it "gives up on a server that goes silent, instead of hanging the run" do
    server = TCPServer.new("127.0.0.1", 0)
    done = Channel(Nil).new(1)
    spawn do
      begin
        if client = server.accept?
          begin
            sleep 3.seconds # silent, then hangs up, so this test can't hang
          ensure
            client.close
          end
        end
      ensure
        done.send(nil)
      end
    end
    dest = File.tempname("wasm32-libs-download", nil)
    begin
      expect_raises(IO::TimeoutError) do
        Wasm32Libs.download("http://127.0.0.1:#{server.local_address.port}/#{Wasm32Libs::ASSET}", dest, silence: 300.milliseconds)
      end
      File.exists?(dest).should be_false
    ensure
      server.close
      done.receive
      File.delete?(dest)
    end
  end
end
