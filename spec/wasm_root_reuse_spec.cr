require "spec"
require "../tools/wasm-root/reuse"

private SUM   = "a" * 64
private REPOS = %w[main community]

private def indexes(main : Array(String), community : Array(String)) : Hash(String, Hash(String, Int64))
  {"main" => main.to_h { |f| {f, 1_i64} }, "community" => community.to_h { |f| {f, 1_i64} }}
end

describe WasmRoot::Reuse do
  it "keeps a pinned file that Alpine still lists in the same repository" do
    kept = WasmRoot::Reuse.kept(["# header", "#{SUM}  community/fossil-2.27-r0.apk", ""], REPOS)
    WasmRoot::Reuse.line("fossil-2.27-r0.apk", kept, indexes([] of String, ["fossil-2.27-r0.apk"])).should eq("#{SUM}  community/fossil-2.27-r0.apk")
  end

  it "fetches a pinned file again when Alpine has moved it to the other repository" do
    kept = WasmRoot::Reuse.kept(["#{SUM}  community/fossil-2.27-r0.apk"], REPOS)
    WasmRoot::Reuse.line("fossil-2.27-r0.apk", kept, indexes(["fossil-2.27-r0.apk"], [] of String)).should be_nil
  end

  it "fetches a file listed in both repositories, so pin's ambiguity check runs" do
    kept = WasmRoot::Reuse.kept(["#{SUM}  community/fossil-2.27-r0.apk"], REPOS)
    WasmRoot::Reuse.line("fossil-2.27-r0.apk", kept, indexes(["fossil-2.27-r0.apk"], ["fossil-2.27-r0.apk"])).should be_nil
  end

  it "keeps a line under any repository it's given, so a third would need no change here" do
    kept = WasmRoot::Reuse.kept(["#{SUM}  testing/new-1.0-r0.apk"], REPOS + ["testing"])
    kept.keys.should eq(["testing/new-1.0-r0.apk"])
    index = {"main" => {} of String => Int64, "community" => {} of String => Int64, "testing" => {"new-1.0-r0.apk" => 1_i64}}
    WasmRoot::Reuse.line("new-1.0-r0.apk", kept, index).should eq("#{SUM}  testing/new-1.0-r0.apk")
  end

  it "fetches a new file, and one whose pinned line isn't in pin's shape" do
    kept = WasmRoot::Reuse.kept(["bad  community/fossil-2.27-r0.apk", "#{SUM} community/one-space-1.0-r0.apk", "#{SUM}  other/x-1-r0.apk"], REPOS)
    kept.should be_empty
    index = indexes([] of String, ["fossil-2.27-r0.apk", "one-space-1.0-r0.apk", "new-1.0-r0.apk"])
    ["fossil-2.27-r0.apk", "one-space-1.0-r0.apk", "new-1.0-r0.apk"].each do |file|
      WasmRoot::Reuse.line(file, kept, index).should be_nil
    end
  end
end
