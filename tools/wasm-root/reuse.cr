# Which pin lines `wasm_root pin` may keep instead of fetching their file
# again. A file of its own so spec/wasm_root_reuse_spec.cr can load it.
module WasmRoot
  module Reuse
    # The pin lines of a list, by "repository/file". Only lines in the shape
    # `pin` writes are kept: a SHA-256, two spaces, then a file under one of
    # `repositories` (wasm_root's REPOSITORIES). Comments, blank lines and
    # any other line are left out, so their files are fetched.
    def self.kept(lines : Array(String), repositories : Array(String)) : Hash(String, String)
      lines.each_with_object({} of String => String) do |line, kept|
        sum, _, path = line.partition("  ")
        repository, _, file = path.partition('/')
        next unless sum.matches?(/\A[0-9a-f]{64}\z/) && repositories.includes?(repository) && file.matches?(/\A[^\s\/]+\.apk\z/)
        kept[path] = line
      end
    end

    # `file`'s kept line, when today's signature-checked indexes (file =>
    # size, by repository) list it in exactly one repository and the line
    # names that one; nil when the file is new, has moved, or is listed in
    # more than one repository: then it is fetched and checked as new.
    def self.line(file : String, kept : Hash(String, String), indexes : Hash(String, Hash(String, Int64))) : String?
      listed = indexes.keys.select { |repository| indexes[repository].has_key?(file) }
      kept["#{listed.first}/#{file}"]? if listed.size == 1
    end
  end
end
