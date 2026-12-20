require "spec"
require "file_utils"
require "../src/web/docs"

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

  it "fails on a folder it can't read, rather than listing part of the docs" do
    dir = File.tempname("docs-list", nil)
    locked = File.join(dir, "locked")
    begin
      FileUtils.mkdir_p(locked)
      File.write(File.join(dir, "index.html"), "x")
      File.chmod(locked, 0o000)
      # Run with privileges that read any folder (root, as in the gate's
      # user namespace), mode 000 locks nothing, so there's nothing to show.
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
