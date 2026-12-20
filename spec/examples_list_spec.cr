require "./spec_helper"
require "../src/web/cgi"

# examples/robots.txt is the list src/web/cgi.cr's EXAMPLES embeds (read at
# compile time, with no command). The robots are the examples/*.cr files that
# aren't hidden (as ci.cr's example builds and the old `ls` glob see them),
# in file-name order, ".cr" included, as `ls` sorted them. Adding or removing
# one fails here until the list matches (How we build §2).
private EXAMPLES_DIR = File.expand_path("../examples", __DIR__)

private def robot_files : Array(String)
  Dir.children(EXAMPLES_DIR).select { |name| name.ends_with?(".cr") && !name.starts_with?(".") }.sort
end

describe "examples/robots.txt" do
  it "names every examples/*.cr robot, in file-name order, and nothing else" do
    listed = File.read(File.join(EXAMPLES_DIR, "robots.txt")).lines.reject(&.empty?)
    listed.should eq(robot_files.map(&.rchop(".cr")))
  end

  it "stops the build when the list is empty, saying so" do
    dir = File.tempname("examples-list", nil)
    begin
      Dir.mkdir(dir)
      FileUtils.cp_r(File.expand_path("../src", __DIR__), File.join(dir, "src"))
      FileUtils.mkdir_p(File.join(dir, "examples"))
      File.write(File.join(dir, "examples", "robots.txt"), "\n")
      File.write(File.join(dir, "t.cr"), %(require "./src/web/cgi"\nputs CrystalRobots::Web::EXAMPLES.size\n))
      output = IO::Memory.new
      status = Process.run("crystal", ["build", "--no-codegen", "t.cr"], chdir: dir, output: output, error: output)
      status.success?.should be_false
      output.to_s.should contain("examples/robots.txt lists no robots")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "is what EXAMPLES embeds: each robot's own source, in that order" do
    CrystalRobots::Web::EXAMPLES.keys.should eq(robot_files.map(&.rchop(".cr")))
    CrystalRobots::Web::EXAMPLES.each do |name, source|
      source.should eq(File.read(File.join(EXAMPLES_DIR, "#{name}.cr")))
    end
  end
end
