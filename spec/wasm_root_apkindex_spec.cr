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
        if client = server.accept?
          while (line = client.gets) && !line.chomp.empty?
          end
          client << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
          client.close
        end
      end
      begin
        sizes = WasmRoot::ApkIndex.load("http://127.0.0.1:#{server.local_address.port}/main/x86_64/APKINDEX.tar.gz")
        sizes["tiny-1.0-r2.apk"].should eq(5)
      ensure
        server.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
