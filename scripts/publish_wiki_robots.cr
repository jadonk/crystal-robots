# Publish robots/*.md as Fossil wiki pages named robot/NAME, creating or
# updating each page. Run on the host against the served repository:
#
#   crystal run scripts/publish_wiki_robots.cr -- -R /path/to/crystal-robots.fossil
#
# Without -R the repository of the current checkout is used. Fossil's own
# output and warnings are shown as it writes them, and a failed fossil call
# stops the run. Stricter than the sh it replaces (How we build §6): it takes
# no arguments or exactly "-R REPOSITORY" and refuses anything else (the sh
# ignored other arguments), so a bare -R is refused rather than taken as "the
# checkout's"; and a page counts as existing only when its name matches
# exactly.

usage = "usage: crystal run scripts/publish_wiki_robots.cr -- [-R REPOSITORY]"
at = case ARGV.size
     when 0 then [] of String
     when 2
       abort usage unless ARGV[0] == "-R" && !ARGV[1].empty?
       ["-R", ARGV[1]]
     else
       abort usage
     end

# fossil ARGS, its stderr shown as it comes; its stdout too unless `capture`,
# when it's returned instead. Stops the run if fossil fails.
def fossil(args : Array(String), capture = false) : String
  output = capture ? IO::Memory.new : STDOUT
  status = Process.run("fossil", args, output: output, error: STDERR)
  abort "fossil #{args.first(2).join(" ")} failed (exit #{status})" unless status.success?
  capture ? output.to_s : ""
end

existing = fossil(["wiki", "list"] + at, capture: true).lines.map(&.strip).to_set
folder = File.expand_path("../robots", __DIR__)
# As the shell's robots/*.md did: no hidden files (a .draft.md stays unpublished).
robots = Dir.children(folder).select { |name| name.ends_with?(".md") && !name.starts_with?(".") }.sort
abort "no .md files in #{folder} to publish" if robots.empty?
robots.each do |file|
  name = "robot/#{File.basename(file, ".md")}"
  verb, what = existing.includes?(name) ? {"commit", "updated"} : {"create", "created"}
  fossil(["wiki", verb, name, File.join(folder, file), "-M", "markdown"] + at)
  puts "#{what} #{name}"
end
