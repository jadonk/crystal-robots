# Install the Crystal Robots CGI into a Fossil extension root.
#
#   crystal run scripts/install_extroot.cr -- EXTROOT
#
# Creates the symlink EXTROOT/crystal-robots -> CHECKOUT/bin/crystal-robots,
# so `fossil server --extroot EXTROOT` serves the app at /ext/crystal-robots
# and a rebuild (`shards build`) is the deploy. EXTROOT is used as given (a
# relative one from the current folder), so ".." follows links as the system
# does. Stricter than the sh it replaces (How we build §6): exactly one
# EXTROOT; bin/crystal-robots must be an executable file, not a folder; and a
# real file or folder at EXTROOT/crystal-robots is refused, not replaced.
require "file_utils"

unless ARGV.size == 1 && !ARGV[0].empty?
  STDERR.puts "usage: crystal run scripts/install_extroot.cr -- EXTROOT"
  exit 2
end
extroot = ARGV[0]
bin = File.expand_path("../bin/crystal-robots", __DIR__)
unless File.file?(bin) && File::Info.executable?(bin)
  STDERR.puts "#{bin} is not built; run 'shards build' first"
  exit 1
end
FileUtils.mkdir_p(extroot)
link = File.join(extroot, "crystal-robots")
if File.symlink?(link)
  File.delete(link)
elsif File.exists?(link)
  STDERR.puts "#{link} exists and is not a link; not replacing it"
  exit 1
end
File.symlink(bin, link)
puts "#{link} -> #{bin}"
