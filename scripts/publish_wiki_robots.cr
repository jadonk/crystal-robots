# Publish robots/*.md as Fossil wiki pages named robot/NAME, creating or
# updating each page. Run on the host against the served repository:
#
#   crystal run scripts/publish_wiki_robots.cr -- -R /path/to/crystal-robots.fossil
#
# Without -R the repository of the current checkout is used. A Crystal port
# of the earlier publish_wiki_robots.sh (How we build §6). Each fossil call's
# failure stops the run with fossil's own words.

repo = nil.as(String?)
case ARGV.size
when 0
when 2
  abort "usage: crystal run scripts/publish_wiki_robots.cr -- [-R REPOSITORY]" unless ARGV[0] == "-R" && !ARGV[1].empty?
  repo = ARGV[1]
else
  abort "usage: crystal run scripts/publish_wiki_robots.cr -- [-R REPOSITORY]"
end
at = repo ? ["-R", repo] : [] of String

def fossil(args : Array(String)) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run("fossil", args, output: output, error: error)
  abort "fossil #{args.first(2).join(" ")}: #{error.to_s.strip} (exit #{status})" unless status.success?
  output.to_s
end

existing = fossil(["wiki", "list"] + at).lines.map(&.strip).to_set
robots = Dir.glob(File.expand_path("../robots/*.md", __DIR__)).sort
abort "no robots/*.md to publish" if robots.empty?
robots.each do |file|
  name = "robot/#{File.basename(file, ".md")}"
  verb, what = existing.includes?(name) ? {"commit", "updated"} : {"create", "created"}
  fossil(["wiki", verb, name, file, "-M", "markdown"] + at)
  puts "#{what} #{name}"
end
