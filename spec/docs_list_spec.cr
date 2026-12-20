require "spec"
require "file_utils"
require "../src/web/docs"

# Compiles a program that uses Docs::FILES against a staged docs-api (nil:
# none), and gives the compiler's success and output.
private def compile_with(docs : Hash(String, String)?) : {Bool, String}
  dir = File.tempname("docs-macro", nil)
  begin
    FileUtils.mkdir_p(File.join(dir, "src", "web"))
    FileUtils.cp(File.expand_path("../src/web/docs.cr", __DIR__), File.join(dir, "src", "web", "docs.cr"))
    if docs
      FileUtils.mkdir_p(File.join(dir, "docs-api"))
      docs.each { |name, text| File.write(File.join(dir, "docs-api", name), text) }
    end
    File.write(File.join(dir, "t.cr"), %(require "./src/web/docs"\nputs CrystalRobots::Web::Docs::FILES.size\n))
    output = IO::Memory.new
    status = Process.run("crystal", ["build", "--no-codegen", "t.cr"], chdir: dir, output: output, error: output)
    {status.success?, output.to_s}
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe "CrystalRobots::Web::Docs.list" do
  it "lists the pages to embed, nested and sorted, leaving out the search box's files and the list itself" do
    dir = File.tempname("docs-list", nil)
    begin
      FileUtils.mkdir_p(File.join(dir, "CrystalRobots", "Web"))
      %w[index.html CrystalRobots.html CrystalRobots/Web/CGI.html search-index.js index.json embedded-files.txt].each do |name|
        File.write(File.join(dir, name), "x")
      end
      CrystalRobots::Web::Docs.list(dir).should eq(["CrystalRobots.html", "CrystalRobots/Web/CGI.html", "index.html"])
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "stops the build when docs-api has no list, or an empty one, saying what to do" do
    ok, said = compile_with({"index.html" => "x"})
    ok.should be_false
    said.should contain("docs-api has no embedded-files.txt")
    ok, said = compile_with({"index.html" => "x", "embedded-files.txt" => "\n"})
    ok.should be_false
    said.should contain("docs-api/embedded-files.txt lists no pages")
    ok, said = compile_with({"index.html" => "x", "embedded-files.txt" => "index.html\n"})
    fail "a listed page didn't build:\n#{said}" unless ok
    ok, said = compile_with(nil)
    fail "no docs-api didn't build:\n#{said}" unless ok
  end

  it "fails on a folder it can't read, rather than listing part of the docs" do
    dir = File.tempname("docs-list", nil)
    locked = File.join(dir, "locked")
    begin
      FileUtils.mkdir_p(locked)
      File.write(File.join(dir, "index.html"), "x")
      File.chmod(locked, 0o000)
      # Run with privileges that read any folder, mode 000 locks nothing, so
      # there's nothing to show.
      if File::Info.readable?(locked)
        pending!("mode 000 doesn't stop this user reading a folder")
      end
      expect_raises(File::Error) { CrystalRobots::Web::Docs.list(dir) }
    ensure
      File.chmod(locked, 0o700) if Dir.exists?(locked)
      FileUtils.rm_rf(dir)
    end
  end
end
