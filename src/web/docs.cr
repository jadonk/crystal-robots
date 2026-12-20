# API documentation, built by `bin/crystal-robots build-docs` (which runs
# `crystal docs` into `docs-api/`, an ignored directory) and embedded into
# the binary at compile time, the way Ollama-Codex embeds its own docs.
#
# The generated pages are not served as they are: their own UI needs an
# inline script that Fossil's content security policy blocks. Instead each
# page's body is extracted, its scripts and search box dropped, its type
# index kept as plain links, and the result wrapped in Fossil's
# `fossil-doc` div so the repository skin frames it, the same approach as
# Ollama-Codex's docs CGI. The doc-comment content is untouched.
#
# `build-docs` must run before the final `shards build`, or the binary
# ships without docs and the route says so.
require "file_utils"

module CrystalRobots::Web
  module Docs
    DIR = "docs-api"
    # The pages FILES embeds, one path per line relative to DIR, sorted;
    # build-docs writes it (see `list`).
    LIST = "embedded-files.txt"

    # path relative to DIR => file content, captured when the binary was
    # built. search-index.js and index.json are left out: they only back
    # crystal-docs' own search box, which the page transform below drops.
    FILES = {% begin %}
      {
        {% root = "#{__DIR__}/../../docs-api" %}
        # No docs-api (before build-docs, as in specs and the bootstrap build)
        # embeds none. When it is there, the pages embedded are the ones
        # build-docs listed in docs-api/embedded-files.txt (LIST), read here
        # with read_file, so no command runs at compile time (How we build
        # §6). A docs-api without that list (one made before build-docs wrote
        # it) stops the build saying what to do (§5).
        {% if file_exists?(root) && !file_exists?(root + "/embedded-files.txt") %}
          {% raise "docs-api has no embedded-files.txt (it predates build-docs writing one): delete docs-api, build, then run `bin/crystal-robots build-docs`" %}
        {% end %}
        {% files = file_exists?(root) ? read_file(root + "/embedded-files.txt").lines.reject(&.empty?) : [] of String %}
        {% if file_exists?(root) && files.empty? %}
          {% raise "docs-api/embedded-files.txt lists no pages: run `bin/crystal-robots build-docs` again" %}
        {% end %}
        {% if files.empty? %}
          "" => "",
        {% else %}
          {% for name in files %}
            {{ name }} => {{ read_file(root + "/" + name) }},
          {% end %}
        {% end %}
      }
    {% end %}

    MIME = {
      ".json" => "application/json",
      ".svg"  => "image/svg+xml",
      ".png"  => "image/png",
      ".txt"  => "text/plain; charset=utf-8",
    }

    # Styles for the extracted content, inline because Fossil's policy allows
    # inline styles and forbids scripts. Scoped under .crystal-docs.
    STYLE = <<-CSS
      <style>
      .crystal-docs .types-list { font-size: 90%; margin-bottom: 1.5em }
      .crystal-docs .types-list ul { list-style: none; padding-left: 1em; margin: 0 }
      .crystal-docs .types-list li { margin: 0.1em 0 }
      .crystal-docs .main-content h1.type-name { font-size: 1.6em }
      .crystal-docs .superclass-hierarchy { list-style: none; padding: 0 }
      .crystal-docs .superclass-hierarchy li { display: inline }
      .crystal-docs .superclass-hierarchy li:not(:first-child):before { content: " < " }
      .crystal-docs .list-summary { list-style: none; padding-left: 0 }
      .crystal-docs .entry-summary { margin: 0.25em 0 }
      .crystal-docs .entry-detail { border-top: 1px solid #ccc; padding-top: 0.5em; margin-top: 1em }
      .crystal-docs .signature { font-family: monospace }
      .crystal-docs .anchor { text-decoration: none; margin-right: 0.3em }
      .crystal-docs .octicon-link { display: none }
      .crystal-docs pre { padding: 0.5em; overflow-x: auto; background: rgba(127,127,127,0.12) }
      .crystal-docs .search-box, .crystal-docs .search-results, .crystal-docs .sidebar-header { display: none }
      </style>
      CSS

    # True when the binary carries a built documentation set.
    def self.built? : Bool
      FILES.has_key?("index.html")
    end

    def self.mime(path : String) : String
      MIME[File.extname(path)]? || "application/octet-stream"
    end

    # A raw (non-HTML) asset, or nil. Stylesheets and scripts are never
    # served: the page transform replaces them.
    def self.asset(path : String) : String?
      return nil if path.includes?("..") || path.ends_with?(".css") || path.ends_with?(".js")
      FILES[path]?
    end

    # A generated page transformed for the Fossil chrome, or nil. Returns the
    # page title and the HTML fragment for a `fossil-doc` wrapper.
    def self.page(path : String) : {String, String}?
      return nil if path.includes?("..") || !path.ends_with?(".html")
      html = FILES[path]?
      return nil unless html
      title = html[/<title>(.*?)<\/title>/m, 1]? || "API"
      title = title.split(" - ")[0]
      body = html[/<body[^>]*>(.*)<\/body>/m, 1]? || html
      body = body.gsub(/<script.*?<\/script>/mi, "")
      body = body.gsub(/<input[^>]*>/i, "")
      body = body.gsub(/<link[^>]*>/i, "")
      # belt and braces: the generator is trusted, but strip anything that
      # would still run script if that ever changed.
      body = body.gsub(/\s+on\w+\s*=\s*"[^"]*"/i, "")
      body = body.gsub(/\s+on\w+\s*=\s*'[^']*'/i, "")
      body = body.gsub(/(href|src)(\s*=\s*")javascript:[^"]*(")/i, "\\1\\2#\\3")
      body = body.gsub(/(href|src)(\s*=\s*')javascript:[^']*(')/i, "\\1\\2#\\3")
      # relative links inside the generated site keep working because the
      # page keeps its place in the tree; only absolute-root links would not
      {title, STYLE + "<div class=\"crystal-docs\">" + body + "</div>"}
    end

    # The checkout's own folders that its absolute path is followed by in the
    # generated pages (see build).
    TOP_FOLDERS = %w[src examples docs-api]

    # Run `crystal docs` for the prelude (the robot API) and the compiler,
    # into DIR. Called by the `build-docs` subcommand, from the checkout.
    #
    # The pages must be the same from any checkout, since the binary (and
    # app.wasm) embeds them, and ci.cr's reproduction builds them again in a
    # copy. So:
    # - it refuses to run outside a crystal-robots checkout, then empties DIR
    #   (`crystal docs -o` never clears it, and a stale page would ship); a
    #   failed removal stops it;
    # - --source-url-pattern is empty, so no page links to its source: crystal
    #   docs would otherwise take a link pattern from a git checkout's origin
    #   remote and a ref from `git rev-parse`, which a copy without .git lacks
    #   (it reads README.md, and shard.yml only for a missing name or version);
    # - afterwards the checkout's absolute path, which macros using __DIR__
    #   (CrystalRobots::CHECKIN, the examples list in CrystalRobots::Web, FILES
    #   above) write into the pages and the search index, is removed where it
    #   is followed by one of the checkout's own folders (TOP_FOLDERS), leaving
    #   src/...-relative paths.
    # Assumed, not handled: the path appears only as-is (it needs no HTML or
    # JSON escaping: no quotes, ampersands, angle brackets or backslashes),
    # and has no spaces, which embedded-files.txt (one path per line) and
    # src/web/cgi.cr's `ls` of examples/ would split on anyway.
    def self.build(version : String) : Bool
      unless File.file?("src/crystal-robots.cr")
        abort "build-docs: #{Dir.current} is not a crystal-robots checkout (no src/crystal-robots.cr)"
      end
      FileUtils.rm_r(DIR) if File.exists?(DIR) || File.symlink?(DIR)
      args = ["docs", "-o", DIR, "--project-name", "crystal-robots", "--project-version", version,
              "--source-url-pattern=", "--canonical-base-url", "/ext/crystal-robots/docs/",
              "src/prelude.cr", "src/crystal-robots.cr"]
      status = Process.run("crystal", args, output: STDOUT, error: STDERR)
      return false unless status.success?
      checkout = Dir.current + "/"
      Dir.glob("#{DIR}/**/*").each do |file|
        next unless File.file?(file)
        text = File.read(file)
        next unless text.includes?(checkout)
        TOP_FOLDERS.each { |folder| text = text.gsub(checkout + folder + "/", folder + "/") }
        File.write(file, text)
      end
      # Written whole or not at all: a cut list would embed part of the docs.
      partial = File.join(DIR, LIST + ".part")
      File.write(partial, list(DIR).join("\n") + "\n")
      File.rename(partial, File.join(DIR, LIST))
      true
    end

    # The files under `dir` that FILES embeds, relative to it and sorted:
    # all but search-index.js and index.json (they back crystal-docs' own
    # search box, which the docs page drops) and LIST itself. A folder that
    # can't be read raises with its reason, so build-docs fails rather than
    # listing part of the docs (How we build §5).
    def self.list(dir : String, prefix : String = "") : Array(String)
      names = [] of String
      Dir.children(dir).each do |name|
        path = File.join(dir, name)
        relative = prefix.empty? ? name : "#{prefix}/#{name}"
        info = File.info(path, follow_symlinks: false)
        if info.directory?
          names.concat(list(path, relative))
        elsif info.file? && !{"search-index.js", "index.json", LIST, LIST + ".part"}.includes?(name)
          names << relative
        end
      end
      names.sort
    end
  end
end
