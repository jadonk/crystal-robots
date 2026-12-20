require "spec"

# wasm_root.cr runs its command line when loaded, so no test can call its
# seed and make. This reads it instead: every download in it must go through
# its `download` (WasmRoot::Fetch, with the 60-second silence limit; its
# tests are spec/wasm_root_fetch_spec.cr), never the older downloader or
# Crystal's web client, which have no limit.
private SOURCE = File.read(File.expand_path("../tools/wasm-root/wasm_root.cr", __DIR__))

describe "tools/wasm-root/wasm_root.cr's downloads" do
  it "never uses a downloader without a time limit" do
    SOURCE.should_not contain("BrowserRootfs.fetch")
    SOURCE.should_not contain("HTTP::Client")
  end

  it "downloads the base system and every pinned package through download" do
    SOURCE.should match(/def self\.download\(url : String\) : Bytes\n\s+Fetch\.get\(url\)/)
    SOURCE.scan(/^\s+download\((url|pin\.url)\)$/m).map(&.[1]).sort.should eq(["pin.url", "url"])
  end
end
