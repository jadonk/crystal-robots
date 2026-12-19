require "spec"
require "file_utils"
require "../tools/browser-rootfs/ci_chromium"

describe CiChromium do
  it "writes an executable exec of Alpine's Chromium where ci_shims' chromium-browser shim looks" do
    root = Path[File.tempname("ci-chromium", nil)]
    begin
      Dir.mkdir(root)
      CiChromium.write(root)
      file = root / "usr/local/bin/ci-chromium"
      File.read(file).should eq("#!/bin/sh\nexec /usr/lib/chromium/chromium \"$@\"\n")
      (File.info(file).permissions.value & 0o777).should eq(0o755)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
