# Install the Crystal Robots CGI into a Fossil extension root.
#
#   crystal run scripts/install_extroot.cr -- EXTROOT
#
# Creates the symlink EXTROOT/crystal-robots -> CHECKOUT/bin/crystal-robots,
# so `fossil server --extroot EXTROOT` serves the app at /ext/crystal-robots
# and a rebuild (`shards build`) is the deploy. A Crystal port of the earlier
# install_extroot.sh (How we build §6).
require "file_utils"

unless ARGV.size == 1 && !ARGV[0].empty?
  STDERR.puts "usage: crystal run scripts/install_extroot.cr -- EXTROOT"
  exit 2
end
extroot = File.expand_path(ARGV[0])
bin = File.expand_path("../bin/crystal-robots", __DIR__)
unless File.file?(bin) && File::Info.executable?(bin)
  STDERR.puts "#{bin} is not built; run 'shards build' first"
  exit 1
end
FileUtils.mkdir_p(extroot)
link = File.join(extroot, "crystal-robots")
# Replace an earlier link (ln -sfn did), but never a real file or folder.
if File.symlink?(link)
  File.delete(link)
elsif File.exists?(link)
  STDERR.puts "#{link} exists and is not a link; not replacing it"
  exit 1
end
File.symlink(bin, link)
puts "#{link} -> #{bin}"
