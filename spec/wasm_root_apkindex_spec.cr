require "spec"
require "socket"
require "file_utils"
require "../tools/wasm-root/apkindex"

# Two entries as Alpine's APKINDEX writes them (fields trimmed).
private INDEX = <<-TEXT
  P:ada-libs
  V:3.3.0-r0
  A:x86_64
  S:234020
  I:700480

  P:tiny
  V:1.0-r2
  A:x86_64
  S:5
  I:10

  TEXT

describe WasmRoot::ApkIndex do
  it "reads each package file's size from APKINDEX" do
    sizes = WasmRoot::ApkIndex.parse(INDEX)
    sizes.should eq({"ada-libs-3.3.0-r0.apk" => 234020_i64, "tiny-1.0-r2.apk" => 5_i64})
  end

  it "accepts a download as long as the index says" do
    WasmRoot::ApkIndex.check("tiny-1.0-r2.apk", "hello".to_slice, WasmRoot::ApkIndex.parse(INDEX))
  end

  it "refuses a download cut short, however the reply was framed" do
    error = expect_raises(WasmRoot::ApkIndex::Error) do
      WasmRoot::ApkIndex.check("tiny-1.0-r2.apk", "hel".to_slice, WasmRoot::ApkIndex.parse(INDEX))
    end
    error.message.should eq("tiny-1.0-r2.apk: got 3 bytes, APKINDEX says 5")
  end

  it "refuses a padded download" do
    error = expect_raises(WasmRoot::ApkIndex::Error) do
      WasmRoot::ApkIndex.check("tiny-1.0-r2.apk", "hello world".to_slice, WasmRoot::ApkIndex.parse(INDEX))
    end
    error.message.should eq("tiny-1.0-r2.apk: got 11 bytes, APKINDEX says 5")
  end

  it "refuses a file the index doesn't list" do
    error = expect_raises(WasmRoot::ApkIndex::Error) do
      WasmRoot::ApkIndex.check("other-1.apk", "hello".to_slice, WasmRoot::ApkIndex.parse(INDEX))
    end
    error.message.should eq("other-1.apk: not in APKINDEX")
  end

  it "refuses an entry with two sizes, and a package listed twice, rather than keep either" do
    error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.parse("P:tiny\nV:1.0-r2\nS:5\nS:3\n") }
    error.message.should eq("APKINDEX: field S: given twice in one entry (5, 3)")
    error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.parse(INDEX + "\nP:tiny\nV:1.0-r2\nS:3\n") }
    error.message.should eq("APKINDEX: tiny-1.0-r2.apk is listed twice")
  end

  it "refuses an entry with an empty repeated size, a missing size, or a size of 0" do
    error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.parse("P:tiny\nV:1\nS:5\nS:\n") }
    error.message.should eq("APKINDEX: field S: given twice in one entry (5, )")
    error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.parse(INDEX + "\nP:tiny\nV:1.0-r2\n") }
    error.message.not_nil!.should start_with("APKINDEX: an entry lacks P:, V: or S:")
    error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.parse("P:tiny\nV:1\nS:0\n") }
    error.message.should eq("APKINDEX: tiny 1: S:0 is not a size")
  end

  it "refuses, in pin's own download path, a reply that is whole by its framing but short by the index" do
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while client = server.accept?
        path = client.gets.to_s.split(' ')[1]? || "/"
        while (line = client.gets) && !line.chomp.empty?
        end
        client << case path
        when "/short" then "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nhel"
        when "/whole" then "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        else               "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        end
        client.close
      end
    end
    begin
      base = "http://127.0.0.1:#{server.local_address.port}"
      sizes = WasmRoot::ApkIndex.parse(INDEX)
      error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.fetch_checked("#{base}/short", "tiny-1.0-r2.apk", sizes) }
      error.message.should eq("tiny-1.0-r2.apk: got 3 bytes, APKINDEX says 5")
      WasmRoot::ApkIndex.fetch_checked("#{base}/whole", "tiny-1.0-r2.apk", sizes).not_nil!.size.should eq(5)
      WasmRoot::ApkIndex.fetch_checked("#{base}/gone", "tiny-1.0-r2.apk", sizes).should be_nil
    ensure
      server.close
    end
  end

  it "verifies a native index against the root's keys, a cross-architecture one against the target's" do
    WasmRoot::ApkIndex.verify_command("/var/cache/i.tar.gz", cross: false).should eq(["apk", "verify", "/var/cache/i.tar.gz"])
    WasmRoot::ApkIndex.verify_command("/var/cache/i.tar.gz", cross: true).should eq(
      ["apk", "--keys-dir", "/mnt/target/etc/apk/keys", "verify", "/var/cache/i.tar.gz"])
  end

  it "loads the sizes from an APKINDEX.tar.gz, as served" do
    dir = File.tempname("apkindex", nil)
    Dir.mkdir(dir)
    begin
      File.write(File.join(dir, "APKINDEX"), INDEX)
      File.write(File.join(dir, "DESCRIPTION"), "v3.23")
      archive = File.join(dir, "APKINDEX.tar.gz")
      Process.run("tar", ["-czf", archive, "-C", dir, "DESCRIPTION", "APKINDEX"]).success?.should be_true
      body = File.read(archive)
      server = TCPServer.new("127.0.0.1", 0)
      spawn do
        while client = server.accept?
          while (line = client.gets) && !line.chomp.empty?
          end
          client << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
          client.close
        end
      end
      begin
        url = "http://127.0.0.1:#{server.local_address.port}/main/x86_64/APKINDEX.tar.gz"
        seen = [] of Int32
        sizes = WasmRoot::ApkIndex.load(url, ->(archive : Bytes) { seen << archive.size; nil })
        sizes["tiny-1.0-r2.apk"].should eq(5)
        # The signature check is given the archive as downloaded.
        seen.should eq([body.bytesize])
        # A failed signature check stops the load before any size is read.
        refuse = ->(_archive : Bytes) { raise WasmRoot::ApkIndex::Error.new("apk verify: BAD signature (exit 1)"); nil }
        error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.load(url, refuse) }
        error.message.should eq("apk verify: BAD signature (exit 1)")
        # And before tar: served bytes that aren't an archive at all still get
        # the verifier's refusal, not tar's.
        body = "not a gzip archive"
        error = expect_raises(WasmRoot::ApkIndex::Error) { WasmRoot::ApkIndex.load(url, refuse) }
        error.message.should eq("apk verify: BAD signature (exit 1)")
      ensure
        server.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
