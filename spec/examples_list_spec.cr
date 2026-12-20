require "spec"

# examples/robots.txt is the list src/web/cgi.cr's EXAMPLES embeds (read at
# compile time, with no command). It must name exactly the examples/*.cr
# files, in name order, so adding or removing an example fails here until the
# list matches (How we build §2).
describe "examples/robots.txt" do
  it "names every examples/*.cr robot, sorted, and nothing else" do
    folder = File.expand_path("../examples", __DIR__)
    on_disk = Dir.children(folder).select(&.ends_with?(".cr")).map(&.rchop(".cr")).sort
    listed = File.read(File.join(folder, "robots.txt")).lines.reject(&.empty?)
    listed.should eq(on_disk)
  end
end
