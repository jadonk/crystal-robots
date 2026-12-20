# The Fossil CGI extension. See docs/PLAN.md Phase 5.
#
# `bin/crystal-robots` serves this when Fossil runs it from the extroot
# (`GATEWAY_INTERFACE` is set). Replies are `text/x-markdown`, so Fossil
# wraps them in the repository skin and renders Pikchr fences; the app never
# emits a full HTML page. Identity is `FOSSIL_USER`, permissions are
# `FOSSIL_CAPABILITIES`, both supplied by Fossil.
require "http/params"
require "html"
require "json"
require "uri"
require "../compiler"
require "../battle/field"
require "../battle/step_robot"
require "../battle/svg_replay"
require "../tournament/tournament"
require "./docs"
require "./robot_api"
require "./host_query"

module CrystalRobots::Web
  # The example robots, embedded at compile time so the CGI needs no
  # filesystem access: those named in examples/robots.txt, one per line, in
  # file-name order (as `ls examples/*.cr` gave), read with read_file, so no
  # command runs at compile time (How we build §6). An empty list stops the
  # build. spec/examples_list_spec.cr checks the list and EXAMPLES against
  # the examples/*.cr files (§2).
  EXAMPLES = {% begin %}
    {
      {% names = read_file("#{__DIR__}/../../examples/robots.txt").lines.reject(&.empty?) %}
      {% if names.empty? %}
        {% raise "examples/robots.txt lists no robots: list each examples/*.cr there, one name per line" %}
      {% end %}
      {% for name in names %}
        {{ name }} => {{ read_file("#{__DIR__}/../../examples/" + name + ".cr") }},
      {% end %}
    }
  {% end %}

  # Robots saved as Fossil wiki pages. A page named `robot/<name>` holds
  # Markdown with exactly one fenced code block, which is the robot source.
  #
  # All pages are read in ONE `fossil sql --readonly` query over the wiki
  # tables (latest version of every `robot/*` page, as hex so the rows stay
  # one line each); names, descriptions and sources come from that single
  # read, nothing is cached across requests, and the repository is opened
  # read-only so no write, temporary or otherwise, leaves the workspace.
  class WikiRobots
    PREFIX = "robot/"
    FENCE  = /^(`{3,})[^\n]*\n(.*?)\n\1[ \t]*$/m
    # Names are what shows in headings, links and labels; keep them plain.
    NAME = /\A[A-Za-z0-9][A-Za-z0-9 _.-]{0,39}\z/

    QUERY = "SELECT substr(tag.tagname, 6) || ' ' || hex(content(b.uuid)) " \
            "FROM tagxref JOIN tag USING(tagid) JOIN blob b ON b.rid = tagxref.rid " \
            "WHERE tag.tagname GLOB 'wiki-robot/*' " \
            "AND tagxref.mtime = (SELECT max(mtime) FROM tagxref x WHERE x.tagid = tagxref.tagid) " \
            "ORDER BY tag.tagname, b.rid DESC"

    # name (without prefix) => page text
    getter pages : Hash(String, String)
    getter names : Array(String)

    # Why saved robots are off on this host, shown wherever they would be.
    OFF_REASON = "this server runs crystal-robots as a WebAssembly app, and reading saved robots needs the host's query call, which is not available yet"

    # Saved robots switched off, with the reason pages show: not a failure,
    # and not an empty list either.
    getter off : String?

    def self.switched_off(reason : String = OFF_REASON) : WikiRobots
      new({} of String => String, off: reason)
    end

    # Pages that came back but couldn't be read: "NAME (why)", shown as a
    # note where saved robots are listed (unreadable_note), never dropped
    # quietly (How we build §5).
    getter unreadable : Array(String)

    def initialize(@pages : Hash(String, String), @limit : Int32 = 20_000, @error : String? = nil, @off : String? = nil, @unreadable : Array(String) = [] of String)
      @names = @pages.keys.select { |n| n =~ NAME }.sort
    end

    # "N saved robot pages couldn't be read: …" naming up to five, or nil.
    def unreadable_note : String?
      return nil if @unreadable.empty?
      count = @unreadable.size
      shown = @unreadable.first(5).join("; ")
      more = count > 5 ? "; and #{count - 5} more" : ""
      "#{count} saved robot #{count == 1 ? "page" : "pages"} couldn't be read: #{shown}#{more}."
    end

    # For specs and other readers that already hold the pages.
    def self.from_pages(pages : Hash(String, String), limit : Int32 = 20_000) : WikiRobots
      new(pages.each_with_object({} of String => String) { |(page, text), h| h[page[PREFIX.size..]] = text if page.starts_with?(PREFIX) }, limit)
    end

    # The saved robots as the WebAssembly build reads them through its host
    # (HostQuery): every robot/* wiki page's latest version, HOST_PAGE rows
    # at a time, by name after the last name read. Each row is the name and
    # the artifact in hex, and the artifact's size. Hex, because hosts
    # reshape other cells: Stone gives a BLOB such as content() as base64
    # text, turns a TEXT cell's bad bytes into U+FFFD, ends one at a NUL and
    # splits rows at \x1E and \x1F (wasm-runtime, from Stone 0f5e534fc5);
    # hex is plain ASCII everywhere. A phantom (size -1, no content) isn't
    # listed; an artifact over HOST_ARTIFACT_MAX comes with no text, and the
    # read logs that it skipped it (DEBT.md): HOST_PAGE full ones, at two hex
    # digits a byte, stay well under the host's 16 MiB reply cap. Rows come in name order, newest artifact first, so a tie on the
    # latest time is settled as natively (parse_rows): the first live (not
    # deleted) row of a name wins, even across a page's end.
    HOST_PAGE         =      16
    HOST_ARTIFACT_MAX = 131_072
    HOST_SQL          = "SELECT hex(substr(t.tagname, 6)) AS name_hex, " \
                        "CASE WHEN b.size <= #{HOST_ARTIFACT_MAX} THEN hex(content(b.uuid)) END AS artifact_hex, b.size AS bytes " \
                        "FROM tag t JOIN tagxref x ON x.tagid = t.tagid JOIN blob b ON b.rid = x.rid " \
                        "WHERE t.tagname GLOB 'wiki-robot/*' " \
                        "AND x.mtime = (SELECT max(y.mtime) FROM tagxref y WHERE y.tagid = x.tagid) " \
                        "AND hex(substr(t.tagname, 6)) > ?1 " \
                        "AND b.size >= 0 " \
                        "ORDER BY substr(t.tagname, 6), b.rid DESC LIMIT #{HOST_PAGE}"
    # Pages read at most, inside the host's 256 calls a request.
    HOST_PAGES_MAX = 200
    # Reply bytes read at most in one request. WebAssembly's allocator never
    # frees, a request may use 128 MiB in all, and reading robots can take
    # about nine times their reply's size (measured with pages of many small
    # code fences); past this the read fails rather than the instance.
    HOST_BYTES_MAX = 8 * 1024 * 1024

    # Reads the robots with `call` (HostQuery.call, or a spec's stand-in),
    # which gives the reply's JSON text, or nil when the host gave none. Any
    # refusal, malformed reply, malformed W card, out-of-order page or budget
    # overrun is the read's error, shown as the 500 page with the repository's
    # path taken out (page_text), its whole text on `log`, as a failed fossil
    # read is (How we build §5). Nothing here raises on a reply's shape: on
    # wasm32 a raise traps. A reply JSON.parse rejects (not JSON, or an
    # integer past Int64) still traps there, and the host serves its error page.
    def self.from_host(call : Proc(String, Array(String), String?), repository : String? = nil, log : IO = STDERR) : WikiRobots
      result = host_pages(call)
      unless result.is_a?(QueryError)
        pages, skipped, unreadable = result
        log.puts "crystal-robots: saved robots: skipped #{skipped.join(", ")}" unless skipped.empty?
        log.puts "crystal-robots: saved robots: couldn't read #{unreadable.join("; ")}" unless unreadable.empty?
        return new(pages, unreadable: unreadable)
      end
      log.puts "crystal-robots: saved robots: #{result.message}"
      paths = {} of String => String
      add_repository(paths, repository) if repository && !repository.empty?
      failed(page_text(result.message, paths))
    end

    # The pages read, an entry for each artifact skipped (over
    # HOST_ARTIFACT_MAX), and "NAME (why)" for each page
    # that came back but couldn't be read; or why the read failed.
    def self.host_pages(call : Proc(String, Array(String), String?)) : {Hash(String, String), Array(String), Array(String)} | QueryError
      pages = {} of String => String
      skipped = [] of String
      unreadable = [] of String
      settled = Set(String).new
      # The cursor is the last name in hex, as HOST_SQL compares it: plain
      # ASCII even for a name that isn't UTF-8, in the same order as the bytes.
      after = ""
      after_hex = ""
      read = 0
      HOST_PAGES_MAX.times do
        text = call.call(HOST_SQL, [after_hex]) || return QueryError.new("the host gave no reply to the saved-robot query")
        read += text.bytesize
        return QueryError.new("the saved-robot query's replies passed #{HOST_BYTES_MAX // 1048576} MiB, more than one request can hold") if read > HOST_BYTES_MAX
        rows = host_rows(text)
        return rows if rows.is_a?(QueryError)
        previous = after
        rows.each do |(name, artifact, bytes, _)|
          # Each page's names are past the cursor and never go back.
          unless name > after && name >= previous
            return QueryError.new("the host's saved-robot query listed #{name.inspect} after #{previous.inspect}, out of order")
          end
          previous = name
          next if settled.includes?(name) || !name.starts_with?(PREFIX)
          unless name.valid_encoding?
            unreadable << "#{name.scrub} (its name isn't UTF-8)"
            settled << name
            next
          end
          if artifact.is_a?(QueryError)
            unreadable << "#{name} (#{artifact.message})"
            settled << name
            next
          end
          unless artifact
            # Over HOST_ARTIFACT_MAX: HOST_SQL gives it no text. Logged.
            entry = "#{name} (#{bytes} bytes, over #{HOST_ARTIFACT_MAX})"
            skipped << entry unless skipped.includes?(entry)
            settled << name # its newest version is skipped, not replaced by an older one
            next
          end
          page = wiki_text(artifact)
          if page.is_a?(QueryError)
            # Its newest row can't be read: say so, and don't fall back to an
            # older one, which would show a version the wiki doesn't.
            unreadable << "#{name} (#{page.message})"
            settled << name
            next
          end
          next unless page # a deletion: an older live row of the name may follow
          pages[name[PREFIX.size..]] = page
          settled << name
        end
        return {pages, skipped, unreadable} if rows.size < HOST_PAGE
        # A full page. If its last name has no live row yet, its next rows may
        # be on the next page: start again just before that name.
        last = rows.last
        if settled.includes?(last[0]) || !last[0].starts_with?(PREFIX)
          after, after_hex = last[0], last[3]
        else
          before = rows.reverse_each.find { |row| row[0] != last[0] }
          return QueryError.new("can't page past #{last[0].scrub}: a whole page of its rows has no live version") unless before
          after, after_hex = before[0], before[3]
        end
      end
      QueryError.new("the saved-robot query needed more than #{HOST_PAGES_MAX} pages")
    end

    # A host reply's rows as {name, artifact or nil (SQL NULL), size, name in
    # hex (the next page's cursor)}, or
    # why it isn't one. Only non-raising accessors (as_h?, as_a?, as_s?,
    # as_i64?) touch it.
    def self.host_rows(text : String) : Array({String, String | QueryError | Nil, Int64, String}) | QueryError
      reply = JSON.parse(text).as_h? || return QueryError.new("the host's reply to the saved-robot query isn't a JSON object")
      if error = reply["error"]?
        message = error.as_s? || error.as_h?.try(&.["message"]?).try(&.as_s?) || error.to_json
        return QueryError.new("the host refused the saved-robot query: #{message}")
      end
      rows = reply["rows"]?.try(&.as_a?) || return QueryError.new("the host's reply to the saved-robot query has no rows")
      rows.map do |row|
        cells = row.as_a? || return QueryError.new("the host's saved-robot reply has a row that isn't a list")
        return QueryError.new("the host's saved-robot reply has a row of #{cells.size} cells, not 3") unless cells.size == 3
        name_hex = cells[0].as_s? || return QueryError.new("the host's saved-robot reply has a row with no name")
        # Decoded as it is: a name that isn't UTF-8 is that page's problem
        # (host_pages notes it), not the reply's.
        name = name_hex.hexbytes?.try { |b| String.new(b) } || return QueryError.new("the host's saved-robot reply has a name that isn't hex: #{name_hex[0, 80].inspect}")
        # A number, or text holding one: Stone gives every SQL cell as text.
        bytes = cells[2].as_i64? || cells[2].as_s?.try(&.to_i64?) || return QueryError.new("the host's saved-robot reply has #{name}'s size as #{cells[2].to_json}, not a whole number")
        artifact = cells[1]
        # No text for a page over HOST_ARTIFACT_MAX is HOST_SQL's own choice:
        # skipped, and logged. Under it, no text (SQLite's hex(NULL) is '')
        # means the repository has lost the page's content: unreadable. An
        # artifact that is really empty (size 0) is read, and counted unreadable.
        if artifact.raw.nil? || (artifact.as_s? == "" && bytes > 0)
          next {name, nil.as(String | QueryError | Nil), bytes, name_hex.upcase} if bytes > HOST_ARTIFACT_MAX
          next {name, QueryError.new("the repository has no copy of it").as(String | QueryError | Nil), bytes, name_hex.upcase}
        end
        artifact_hex = artifact.as_s? || return QueryError.new("the host's saved-robot reply has #{name}'s artifact as #{artifact.to_json[0, 80]}, not hex text")
        decoded = artifact_hex.hexbytes?
        read = if !decoded
                 QueryError.new("its artifact came back as text that isn't hex")
               elsif decoded.size != bytes
                 # cut short (or padded) on the way: don't read part of it
                 QueryError.new("its artifact came back as #{decoded.size} bytes, not its #{bytes}")
               else
                 String.new(decoded)
               end
        {name, read.as(String | QueryError | Nil), bytes, name_hex.upcase}
      end
    end

    # The deployed repository, if Fossil told us where it is.
    # A failed read's whole text goes to `log` (stderr: meant for the
    # server's log, which isn't checked on the server); the 500 page gets
    # page_text's version.
    def self.for_repository(repository : String?, log : IO = STDERR) : WikiRobots
      {% if flag?(:wasm32) %}
        # No programs run here, and Process.run would trap: the host's
        # `query` call reads the robots (from_host, HostQuery).
        from_host(->(sql : String, args : Array(String)) { HostQuery.call(sql, args) }, repository, log)
      {% else %}
        return new({} of String => String) unless repository && !repository.empty?
        return new({} of String => String) unless File.exists?(repository)
        program = fossil_program(log)
        # Fossil gets the resolved path, so a link switched mid-query can't
        # make it open (and name) a file the redaction doesn't know.
        resolved = begin
          File.realpath(repository)
        rescue e : File::Error
          log.puts "crystal-robots: saved robots: #{e.message}"
          return failed(page_text(e.message.to_s, layout(repository, program)))
        end
        paths = layout(repository, program)
        add_repository(paths, resolved)
        rows = fossil(program, ["sql", "--readonly", "-R", resolved, QUERY])
        unless rows.is_a?(QueryError)
          pages, unreadable = parse_rows(rows)
          log.puts "crystal-robots: saved robots: couldn't read #{unreadable.join("; ")}" unless unreadable.empty?
          return new(pages, unreadable: unreadable)
        end
        log.puts "crystal-robots: saved robots: #{rows.message}"
        failed(page_text(rows.message, paths))
      {% end %}
    end

    # The server paths a refusal can name, each with the word the page shows
    # instead: the repository as given and as resolved, Fossil's home folder
    # under each tmpfs it may use, and the fossil program when found by path.
    def self.layout(repository : String, program : String) : Hash(String, String)
      paths = {} of String => String
      add_repository(paths, repository)
      resolved = File.realpath(repository) rescue nil
      add_repository(paths, resolved) if resolved
      TMPFS_PLACES.each { |place| paths[File.join(place, FOSSIL_HOME_NAME)] = "<work>" }
      paths[program] = "<fossil>" if program.includes?('/')
      paths
    end

    # A repository's path as <repository>, and its folder as
    # <repository-folder>, so SQLite's FILE-journal, -wal and -shm beside it,
    # or any other file there, don't show either. Only an absolute folder
    # below "/" is listed: "/" would take every slash, and a relative one
    # (like "exit") could match an ordinary word. for_repository also lists
    # the resolved path, whose folder is absolute.
    def self.add_repository(paths : Hash(String, String), repository : String) : Nil
      paths[repository] = "<repository>"
      folder = File.dirname(repository)
      paths[folder] = "<repository-folder>" if folder.starts_with?('/') && folder != "/"
    end

    # A refusal as page viewers see it: Fossil's words and the exit status,
    # with each path in `paths` replaced by its word wherever it occurs
    # (taking a little too much hides nothing; stopping at a guessed path
    # end let "x.fossil-journal" and "x.fossil." through), in one pass over
    # the original text, longest path first at each place, so no
    # replacement is rewritten by a later one; then cut at STDERR_QUOTE
    # characters, so the server's layout doesn't reach the page (How we
    # build §5 keeps the words; the log keeps all of them).
    def self.page_text(message : String, paths : Hash(String, String)) : String
      keys = paths.keys.reject(&.empty?).sort_by { |path| -path.size }
      text = keys.empty? ? message : message.gsub(Regex.new(keys.map { |path| Regex.escape(path) }.join('|'))) { |path| paths[path] }
      text.size > STDERR_QUOTE ? text[0, STDERR_QUOTE] + " …" : text
    end

    # Each row is "<name> <hex>"; the name (a wiki page name after the
    # `robot/` prefix) may itself contain spaces, but the hex payload never
    # does, so the row splits at the LAST space, not the first.
    # Rows come by name, newest artifact first (QUERY's ORDER BY), so a tie on
    # the latest time keeps the first live (not deleted) row of a name, as
    # from_host does. A row that can't be read is noted, as from_host notes it.
    def self.parse_rows(output : String) : {Hash(String, String), Array(String)}
      pages = {} of String => String
      unreadable = [] of String
      settled = Set(String).new
      output.each_line do |line|
        # chomp, not strip: an empty artifact leaves the row ending in the
        # space that separates it from the name.
        row = line.chomp
        row = row[1..-2] if row.starts_with?('\'') && row.ends_with?('\'')
        name, _, hex = row.rpartition(' ')
        next if name.empty? || !name.starts_with?(PREFIX) || settled.includes?(name)
        unless name.valid_encoding?
          unreadable << "#{name.scrub} (its name isn't UTF-8)"
          settled << name
          next
        end
        # An empty artifact decodes to "" and is counted (it has no W card).
        bytes = hex.hexbytes?
        text = bytes ? wiki_text(String.new(bytes)) : QueryError.new("its artifact came back as text that isn't hex")
        if text.is_a?(QueryError)
          # As from_host: noted, and no fall back to an older row.
          unreadable << "#{name} (#{text.message})"
          settled << name
        elsif text
          pages[name[PREFIX.size..]] = text
          settled << name
        end
      end
      {pages, unreadable}
    end

    # The page text inside a wiki artifact: the W card's payload. A deleted
    # page has an empty payload and is not a robot.
    # Nil for an empty W card (a deleted page); a QueryError when there's no
    # W card, or
    # a QueryError when the card's byte count can't be read or runs past the
    # artifact. Never raises: on wasm32 a raise traps.
    def self.wiki_text(artifact : String) : String | QueryError | Nil
      # First, as a regex on text that isn't UTF-8 raises (and traps on wasm32).
      return QueryError.new("its artifact isn't valid UTF-8") unless artifact.valid_encoding?
      m = artifact.match(/^W([^\n]*)(\n|\z)/m)
      return QueryError.new("it has no W card") unless m
      return QueryError.new("its W card ends the artifact, with no text after it") if m[2].empty?
      return QueryError.new("its W card has no size") unless m[1].starts_with?(' ') && m[1].size > 1
      # Decimal digits only: to_i? alone would take "-0" or "+5".
      size = m[1].lchop(' ').matches?(/\A\d+\z/) ? m[1].lchop(' ').to_i? : nil
      return QueryError.new("its W card's size #{m[1].lchop(' ')} isn't a size") unless size
      start = artifact.char_index_to_byte_index(m.end(0).not_nil!)
      return QueryError.new("its W card's size #{m[1].lchop(' ')} isn't a size") unless start
      if size < 0 || size > artifact.bytesize - start
        return QueryError.new("its W card says #{size} bytes, but #{artifact.bytesize - start} follow")
      end
      # Fossil ends the payload with a newline: anything else there means
      # the size is wrong, including a W 0 that has text after it.
      # After that newline the artifact ends, or only its Z card follows:
      # one line of 'Z' and its 32-digit hex checksum (W is the last card
      # before Z).
      rest = start + size + 1
      unless size < artifact.bytesize - start && artifact.byte_at(start + size) == '\n'.ord &&
             (rest == artifact.bytesize || artifact.byte_slice(rest).matches?(/\AZ [0-9a-f]{32}\n?\z/))
        return QueryError.new("its W card says #{size} bytes, but its text doesn't end there")
      end
      return nil if size == 0
      text = artifact.byte_slice(start, size)
      return QueryError.new("its text isn't valid UTF-8 (its W size may cut a character)") unless text.valid_encoding?
      text
    end

    # The first paragraph of the page before its code block, for listings.
    def description(name : String) : String
      page = @pages[name]? || ""
      body = page.split(/^`{3,}/m, 2)[0]
      paragraph = body.split(/\n[ \t]*\n/).map(&.strip).find { |para| !para.empty? && !para.starts_with?("#") } || ""
      text = paragraph.gsub(/\s+/, " ")
      text.size > 160 ? text[0, 157] + "..." : text
    end

    # The source of the robot, or nil if the page has no single fence or the
    # fence is larger than a pasted robot may be.
    def source(name : String) : String?
      return nil unless @names.includes?(name)
      page = @pages[name]? || return nil
      fences = page.scan(FENCE)
      return nil unless fences.size == 1
      src = fences[0][2]
      src.size <= @limit ? src : nil
    end

    # Why the saved robots could not be read, or nil. A failed read shows
    # the app's 500 page (`CGI#read_failure`) instead of an empty
    # listing. It is a value, not an exception: on wasm32 a `raise` traps
    # the instance before any `rescue` runs (`src/browser.cr`).
    getter error : String?

    def self.failed(message : String) : WikiRobots
      new({} of String => String, error: message)
    end

    # `fossil sql`'s output, or why it failed.
    record QueryError, message : String

    private def self.fossil(program : String, args : Array(String)) : String | QueryError
      home = fossil_home
      return home if home.is_a?(QueryError)
      scrub = {"GATEWAY_INTERFACE" => nil, "PATH_INFO" => nil, "QUERY_STRING" => nil, "REQUEST_METHOD" => nil,
               "CONTENT_LENGTH" => nil, "SCRIPT_NAME" => nil, "HTTP_COOKIE" => nil,
               "FOSSIL_HOME" => home}
      run(program, args, scrub)
    end

    # The most of a refusal, in characters, the 500 page shows, so a
    # runaway message can't fill it.
    STDERR_QUOTE = 500

    # `program args`'s standard output, or why it failed in its own words:
    # all its stderr and its exit status (How we build §5). The refusal names
    # the program by its base name and its first argument, cut at 60
    # characters.
    def self.run(program : String, args : Array(String), env : Process::Env = nil) : String | QueryError
      output = IO::Memory.new
      error = IO::Memory.new
      name = "#{File.basename(program)} #{args.first?.try { |a| a.size > 60 ? a[0, 60] + " …" : a }}".strip
      status = begin
        Process.run(program, args, env: env, output: output, error: error)
      rescue e
        return QueryError.new("#{name}: #{e.message}")
      end
      return output.to_s if status.success?
      said = error.to_s.strip
      QueryError.new(said.empty? ? "#{name}: exit #{status}" : "#{name}: #{said} (exit #{status})")
    end

    # Fossil needs a writable configuration file even for a --readonly
    # query, and serves an ext CGI only the CGI variables, with no HOME, so
    # without one `fossil sql` refuses to run. The app gives it its own
    # FOSSIL_HOME: a folder on the first tmpfs (in RAM, never on disk), private
    # to this user, as ocx-console's fossil_home does. If it can't be made
    # or isn't private, the read fails saying why (How we build §5), rather
    # than falling back to another folder.
    FOSSIL_HOME_NAME = "crystal-robots-fossil"
    TMPFS_PLACES     = {"/dev/shm", "/run/shm", "/tmp"}

    def self.fossil_home : String | QueryError
      mounts = begin
        File.read("/proc/mounts")
      rescue e : File::Error
        return QueryError.new("Fossil's home folder: can't read /proc/mounts: #{e.message}")
      end
      tmpfs = mounts.lines.compact_map do |line|
        fields = line.split(' ')
        fields[1]? if fields[2]? == "tmpfs"
      end
      place = TMPFS_PLACES.find { |dir| tmpfs.includes?(dir) }
      return QueryError.new("Fossil's home folder: none of #{TMPFS_PLACES.join(", ")} is a tmpfs") unless place
      private_dir(File.join(place, FOSSIL_HOME_NAME))
    end

    # `path` as a folder only this user can use: made with mode 0700 if
    # absent, then checked to be a real folder (not a link), owned by this
    # user, with mode 0700. Its parent is checked first, since the folder's
    # own checks hold only if nobody else can rename or replace it there:
    # the parent must belong to this user or root, and be sticky or
    # writable by its owner alone. Anything else is refused, not repaired.
    def self.private_dir(path : String) : String | QueryError
      uid = LibC.getuid.to_s
      parent = File.dirname(path)
      above = begin
        File.info(parent, follow_symlinks: false)
      rescue e : File::Error
        return QueryError.new("Fossil's home folder #{path}: its parent: #{e.message}")
      end
      return QueryError.new("Fossil's home folder #{path}: its parent #{parent} is not a folder") unless above.directory?
      unless above.owner_id == uid || above.owner_id == "0"
        return QueryError.new("Fossil's home folder #{path}: its parent #{parent} belongs to user #{above.owner_id}, not #{uid} or root")
      end
      if above.permissions.value & 0o022 != 0 && !above.flags.sticky?
        return QueryError.new("Fossil's home folder #{path}: its parent #{parent} has mode #{(above.permissions.value & 0o777).to_s(8)}, writable by others and not sticky")
      end
      # No chmod after mkdir: a umask that clears bits gives a mode the
      # check below refuses, and nothing follows a path that could be
      # swapped between the two calls.
      info = begin
        begin
          Dir.mkdir(path, 0o700)
        rescue File::AlreadyExistsError
        end
        File.info(path, follow_symlinks: false)
      rescue e : File::Error
        return QueryError.new("Fossil's home folder #{path}: #{e.message}")
      end
      return QueryError.new("Fossil's home folder #{path} is not a folder") unless info.directory?
      return QueryError.new("Fossil's home folder #{path} belongs to user #{info.owner_id}, not #{uid}") unless info.owner_id == uid
      mode = info.permissions.value & 0o777
      return QueryError.new("Fossil's home folder #{path} has mode #{mode.to_s(8)}, not 700") unless mode == 0o700
      path
    end

    # The nearest of up to 8 ancestors, from `pid` up, whose program is
    # fossil, by /proc/PID/exe; and what couldn't be read on the way
    # ("/proc/PID/exe: REASON"), so a failed read isn't reported as "no
    # fossil" with its cause lost. `readlink` and `read` are File.readlink and
    # File.read, given so specs can stage a failure.
    def self.ancestor_fossil(pid : String, readlink : Proc(String, String), read : Proc(String, String)) : {String?, Array(String), Bool}
      unread = [] of String
      8.times do
        break if pid == "0" || pid == "1"
        link = ""
        exe = begin
          link = readlink.call("/proc/#{pid}/exe")
          link.rchop(" (deleted)")
        rescue e : IO::Error # File::Error is one; a process gone mid-read raises IO::Error
          unread << "/proc/#{pid}/exe: #{e.message}"
          ""
        end
        # " (deleted)": the running fossil's file was deleted or replaced
        # since it started (an upgrade), so its path may be gone or another version.
        return {exe, unread, link.ends_with?(" (deleted)")} if File.basename(exe) == "fossil"
        parent = begin
          read.call("/proc/#{pid}/stat").split(") ").last.split(' ')[1]?
        rescue e : IO::Error # File::Error is one; a process gone mid-read raises IO::Error
          unread << "/proc/#{pid}/stat: #{e.message}"
          nil
        end
        break unless parent
        pid = parent
      end
      {nil, unread, false}
    end

    # The fossil serving this request, by its full path. OCX's app page
    # gives the program no PATH, so `fossil` alone may not be found. The
    # nearest ancestor process that is fossil (the parent under Fossil's
    # /ext; under OCX's app page, ocx2-cgi's parent), as ocx-console finds
    # it; else PATH's, else a usual place. A fallback says so in one line on
    # `log` (stderr: meant for the server's log), naming the fossil it chose
    # and how, so the read is never quietly served by another fossil (How we
    # build §5).
    def self.fossil_program(log : IO = STDERR) : String
      found = nil.as(String?)
      unread = [] of String
      walked = false
      replaced = false
      {% if flag?(:linux) %}
        found, unread, replaced = ancestor_fossil(LibC.getppid.to_s,
          ->(path : String) { File.readlink(path) }, ->(path : String) { File.read(path) })
        walked = true
      {% end %}
      chosen, note = fossil_note(found, unread, walked, replaced) do
        if on_path = Process.find_executable("fossil")
          {on_path, "from PATH"}
        elsif usual = {"/usr/local/bin/fossil", "/usr/bin/fossil"}.find { |f| File::Info.executable?(f) }
          {usual, "a usual place"}
        else
          {"fossil", "the bare name; none found"}
        end
      end
      log.puts note if note
      chosen
    end

    # The fossil to run and the line to log for it, or nil when there's
    # nothing to say: an ancestor fossil found with every read on the way
    # done. Otherwise the line says what happened, without claiming more:
    # found, but its file deleted or replaced since it started; found after reads that failed; no ancestor lookup on this system; no
    # fossil among the ancestors; or none found among those that could be
    # read. The block gives the fallback and how it was found.
    def self.fossil_note(found : String?, unread : Array(String), walked : Bool, replaced : Bool = false, & : -> {String, String}) : {String, String?}
      failed = unread.empty? ? "" : " (couldn't read #{unread.join(", ")})"
      if found
        if replaced
          return {found, one_line("crystal-robots: saved robots: the running fossil's file was deleted or replaced since it started; using #{found}, which may now be missing or a different version#{failed}")}
        end
        return {found, nil} if unread.empty?
        return {found, one_line("crystal-robots: saved robots: using ancestor #{found}#{failed}")}
      end
      chosen, how = yield
      why = if !walked
              "no ancestor lookup on this system"
            elsif unread.empty?
              "no fossil among the ancestors searched (the nearest 8, short of PID 1)"
            else
              "no fossil found among the ancestors that could be read#{failed}"
            end
      {chosen, one_line("crystal-robots: saved robots: #{why}; using #{chosen} (#{how})")}
    end

    # `text` with line breaks written as \\n and \\r, so a path that holds one
    # can't split the one log line.
    def self.one_line(text : String) : String
      text.gsub('\\', "\\\\").gsub('\n', "\\n").gsub('\r', "\\r")
    end
  end

  class CGI
    getter env : Hash(String, String)
    # The saved robots, read on first use. Specs set them instead.
    setter wiki : WikiRobots?

    def wiki : WikiRobots
      @wiki_read = true
      @wiki ||= WikiRobots.for_repository(env["FOSSIL_REPOSITORY"]?)
    end

    # Saved robots are wiki pages, so seeing them needs Fossil's wiki-read
    # capability (`j`); Setup and Admin imply it.
    def wiki_visible? : Bool
      allowed?("j")
    end

    # A Pikchr string literal: quotes and backslashes escaped, length kept sane.
    def pikchr_text(text : String) : String
      text[0, 40].gsub('\\', "\\\\").gsub('"', "\\\"")
    end

    # OCX's app page runs an installed app at /ext/ocx2-cgi/app/NAME. It gives
    # the app no SCRIPT_NAME: the repository's address is FOSSIL_URI and the
    # whole path is PATH_INFO, seen on the server as /app/NAME[/rest] (the
    # /ext/ocx2-cgi before it is taken too, as ocx-console takes it).
    APP_PATH = %r{\A(?:/ext/ocx2-cgi)?/app/([a-z][a-z0-9-]*)(/.*)?\z}

    # The app's name and the path under it, when OCX's app page runs this.
    getter app : {String, String}?

    def initialize(@env : Hash(String, String) = ENV.to_h, @out : IO = STDOUT, @in : IO = STDIN)
      script = @env["SCRIPT_NAME"]? || ""
      if (script.empty? && @env.has_key?("FOSSIL_URI")) || script.ends_with?("/ext/ocx2-cgi")
        if (m = (@env["PATH_INFO"]? || "").match(APP_PATH))
          @app = {m[1], m[2]? || ""}
        end
      end
    end

    # The repository's address, as FOSSIL_URI names it, without a trailing slash.
    def top : String
      (env["FOSSIL_URI"]? || (env["SCRIPT_NAME"]? || "").sub(%r{/ext(/.*)?\z}, "")).rstrip('/')
    end

    # Links stay inside whatever namespace this binary is served under: the
    # deployed `/ext/robots`, a session preview at `/ext/preview/<id>`, or
    # OCX's app page at `/ext/ocx2-cgi/app/crystal-robots`. Fossil prefixes
    # root-relative links in Markdown with the repository root, so the base
    # always starts at `/ext/`.
    def link_base : String
      if (a = app)
        return "/ext/ocx2-cgi/app/#{a[0]}"
      end
      sn = env["SCRIPT_NAME"]? || ""
      if (i = sn.index("/ext/"))
        sn[i..].rstrip('/')
      else
        "/ext/crystal-robots"
      end
    end

    # Request bounds: the body is capped before it is allocated, sources are
    # capped by length before parsing and by the parser's glyph budget during
    # it (flat robots parse in milliseconds; a pathological operator chain
    # hits the budget instead of the square of its length), and a battle is
    # capped by its cycle limit (a 500k-cycle match of four robots takes
    # about four seconds). Parse and battle also need a real login.
    BODY_LIMIT   = 65_536
    SOURCE_LIMIT = 20_000
    PASTE_LIMIT  =  6_000 # a pasted robot travels in the battle page's links

    # `site/editor` (Phase 6), published to GitHub Pages by
    # `.github/workflows/pages.yml`. Linked from the overview rather than
    # served here: `site/crystal-robots.wasm` is a generated, gitignored
    # build artifact this CGI binary does not embed (unlike the small text
    # assets `Docs` embeds for the API reference), so the editor's static
    # page stays on the static host. `wiki-robots.json`, above, is this
    # binary's half of the contract for offering saved robots in the
    # editor's picker: `site/editor/editor.js` only ever calls it with a
    # `?wiki=<base>` query parameter naming where to find it (no base, no
    # attempt -- see `editor.js`'s module comment), and a plain `fetch`
    # carries no credentials across origins, so this only ever lights up
    # once `site/editor` is reachable from the *same origin* as this CGI
    # app -- a static mount of `site/` alongside the extroot symlink is
    # the planned way, left to trunk-ops, not decided by this ticket.
    # Cross-origin (GitHub Pages fetching this server's cookie-gated JSON)
    # is deliberately not supported: that needs CORS plus credentialed
    # fetch, a bigger security surface than this ticket opens.
    EDITOR_URL = "https://jadonk.github.io/crystal-robots/editor/"

    # The full request path for raw HTML attributes (form actions). Fossil
    # rewrites Markdown link targets with the repository prefix, but not
    # attributes inside raw HTML, so those need `SCRIPT_NAME` verbatim.
    def form_base : String
      return top + link_base if app
      sn = (env["SCRIPT_NAME"]? || "").rstrip('/')
      sn.includes?("/ext/") ? sn : link_base
    end

    # scheme://host, for building an absolute URL a visitor can copy and
    # paste anywhere (a tournament's share link), independent of whatever
    # page it happens to be shown on. Never built from the client-supplied
    # `Host:` header: that header is request data, not configuration, and a
    # crafted one would land unescaped in a share link everyone is handed.
    # `FOSSIL_URL` is the canonical base the server configures once for the
    # repository (Fossil's own fix for the same Host-header trust problem,
    # passed through to ext CGIs). With no such configuration, as under
    # OCX's app page, it is nil: callers then give a root-relative link,
    # which the browser resolves against the page, rather than guess from
    # the request or print a `localhost` link that leads nowhere.
    def request_origin : String?
      configured = env["FOSSIL_URL"]?
      return nil if configured.nil? || configured.empty?
      uri = URI.parse(configured)
      host = uri.host
      return nil unless host
      scheme = uri.scheme || "http"
      default_port = scheme == "https" ? 443 : 80
      port = uri.port && uri.port != default_port ? ":#{uri.port}" : ""
      "#{scheme}://#{host}#{port}"
    end

    def user : String
      env["FOSSIL_USER"]? || ""
    end

    # Fossil's anonymous and nobody logins do not count. Parsing and
    # battling are for named users until the parser's worst cases are
    # bounded well enough to open them up.
    def logged_in? : Bool
      !user.empty? && !{"anonymous", "nobody"}.includes?(user)
    end

    # Fossil's login page returns to `g` afterwards, `sub` being the page
    # under this app's base. Under OCX's app page `g` is the path under the
    # repository, without its leading slash: Fossil's login redirects to
    # the repository's address plus `g`, so the full address would double
    # the repository's prefix (as ocx-console found).
    def login_link(sub : String = path) : String
      back = app ? "#{link_base.lchop('/')}/#{sub}" : "#{form_base}/#{sub}"
      "/login?g=#{URI.encode_www_form(back.rstrip('/'))}"
    end

    # Routes map to capability letters; the repository's grants decide who
    # holds them. Anonymous visitors are sent to log in; a logged-in user
    # without the letter is told which one is missing.
    def login_required : Nil
      if logged_in?
        reply("# Not allowed\n\nThis needs check-in permission (`i`) on the repository, which `#{inline(user)}` does not have. Return to the [overview](#{link_base}).\n", "403 Forbidden")
      else
        reply("# Log in first\n\nParsing and battles need a login with check-in permission. [Log in](#{login_link}) to continue, or return to the [overview](#{link_base}).\n", "403 Forbidden")
      end
    end

    # Battle spends CPU and parse is kept with it until the compiler runs
    # client-side; both need check-in (`i`), Setup and Admin included.
    def may_run? : Bool
      allowed?("i")
    end

    # Fossil provides the effective capability string; the repository's own
    # anonymous/nobody grants decide what the public may do.
    def capabilities : String
      env["FOSSIL_CAPABILITIES"]? || ""
    end

    # Fossil gives FOSSIL_CAPABILITIES as the login's effective set, its
    # u (Reader) and v (Developer) inheritance already applied, so it's used
    # as given: a literal u or v grants nothing more here, as it doesn't in
    # Fossil's own pages. Setup and Admin imply everything. Any one character
    # of `needed` suffices.
    def allowed?(needed : String) : Bool
      caps = capabilities
      return true if caps.includes?('s') || caps.includes?('a')
      needed.each_char.any? { |c| caps.includes?(c) }
    end

    def path : String
      ((a = app) ? a[1] : env["PATH_INFO"]? || "").strip('/')
    end

    def method : String
      env["REQUEST_METHOD"]? || "GET"
    end

    def query : HTTP::Params
      HTTP::Params.parse(env["QUERY_STRING"]? || "")
    end

    # A POST's body, once `body_problem` has read it.
    getter body : String = ""

    # The raw query and body must be valid UTF-8 before anything looks at
    # them. The routes that read them check where they always did, after
    # their permission checks, and answer the 400 page (`bad_input`) from
    # the result: returned, not raised, since on wasm32 a `raise` traps the
    # instance (`src/browser.cr`). A robot's decoded source is checked on
    # its own, in the parse route.
    private def query_problem : String?
      "request is not valid UTF-8" unless (env["QUERY_STRING"]? || "").valid_encoding?
    end

    # Reads the body into `body`, or says why it gets a 400.
    private def body_problem : String?
      length = (env["CONTENT_LENGTH"]? || "0").to_i? || 0
      return nil if length <= 0
      return "request body larger than #{BODY_LIMIT} bytes" if length > BODY_LIMIT
      buffer = Bytes.new(length)
      read = @in.read_fully?(buffer) || 0
      @body = String.new(buffer[0, read])
      return "request body is not valid UTF-8" unless @body.valid_encoding?
      nil
    end

    # A decoded source must be valid UTF-8 where `parse_page` would hand it
    # to the parser: not empty and within `SOURCE_LIMIT`. Elsewhere it goes
    # on as before (a short POST redirects; an oversized one gets the
    # size-limit page).
    private def source_problem(source : String) : String?
      return nil if source.valid_encoding? || source.strip.empty? || source.size > SOURCE_LIMIT
      "source is not valid UTF-8"
    end

    # The battle page's pasted robot, trimmed; empty when blank or longer
    # than `PASTE_LIMIT`. Both the route's check and `battle_page` use it.
    private def pasted_source(q : HTTP::Params) : String
      pasted = (q["src"]? || "").strip
      pasted.size > PASTE_LIMIT ? "" : pasted
    end

    def saved_off_note(reason : String) : String
      "Saved robots are off: #{reason}."
    end

    # A page that needs saved robots while they are off: the reason, as a
    # 503, never an empty or partial page.
    private def saved_off_page : Nil
      reply("# Saved robots are off\n\n#{saved_off_note(wiki.off || "")}\n\nThe built-in example robots still work. Return to the [overview](#{link_base}).\n", "503 Service Unavailable")
    end

    # A battle or tournament that asks for saved robots (`w=`) while they
    # are off gets that page, not a match without them.
    private def asks_for_off_robots? : Bool
      !query.fetch_all("w").empty? && wiki_visible? && !wiki.off.nil?
    end

    private def bad_input(problem : String) : Nil
      plain("400 Bad Request", "400 Bad Request: #{problem}")
    end

    # Every request gets a reply: 400 for bad input, 500 for anything else.
    def serve : Nil
      route
    rescue e
      plain("500 Internal Server Error", "500 Internal Server Error: #{e.class}: #{e.message}")
    end

    def route : Nil
      return forbidden unless allowed?("oh")
      return bad_input("path is not valid UTF-8") unless path.valid_encoding?
      case path
      when ""
        reply(overview)
      when "version"
        reply("#{CrystalRobots.version_line}\n")
      when "docs"
        docs_redirect
      when /\Adocs\/(.*)\z/
        docs_file($1)
      when "parse"
        return login_required unless may_run?
        if (problem = method == "POST" ? body_problem : query_problem)
          return bad_input(problem)
        end
        if method == "POST"
          source = HTTP::Params.parse(body)["source"]? || ""
          # A source this small round-trips through a GET like a pasted
          # battle robot does (`PASTE_LIMIT`, "travels in the battle page's
          # links"): redirecting there means the address bar, refresh and
          # back all land on a URL that reproduces this exact result.
          # A longer source cannot fit in a link, so it is rendered straight
          # from the POST body instead -- never lost, just not bookmarkable.
          if source.size <= PASTE_LIMIT
            redirect("#{form_base}/parse?src=#{URI.encode_www_form(source)}")
          else
            if (problem = source_problem(source))
              return bad_input(problem)
            end
            reply(parse_page(source))
          end
        else
          source = query["src"]? || ""
          if (problem = source_problem(source))
            return bad_input(problem)
          end
          reply(parse_page(source))
        end
      when "battle"
        return login_required unless may_run?
        if (problem = query_problem)
          return bad_input(problem)
        end
        # A pasted robot goes to the parser, so it is checked as /parse's is.
        unless pasted_source(query).valid_encoding?
          return bad_input("source is not valid UTF-8")
        end
        return saved_off_page if asks_for_off_robots?
        reply(battle_page)
      when "tournament"
        if (problem = query_problem)
          return bad_input(problem)
        end
        return saved_off_page if asks_for_off_robots?
        entrants = tournament_entrants(query)
        if (error = read_failure)
          return read_failed_page(error)
        end
        if entrants.empty?
          reply(tournament_form(query.fetch_all("pick")))
        else
          return login_required unless may_run?
          reply(tournament_ladder(query, entrants))
        end
      when /\Aexamples\/([a-z_]+)\z/
        name = $1
        if (src = EXAMPLES[name]?)
          reply(example_page(name, src))
        else
          not_found
        end
      when /\Awiki\/(.+)\z/
        return login_required unless may_run?
        return forbidden unless wiki_visible?
        return saved_off_page if wiki.off
        name = URI.decode($1)
        if (src = wiki.source(name))
          reply(wiki_page(name, src))
        else
          not_found
        end
      when "wiki-robots.json"
        # The browser editor's (Phase 6) picker, for the served site: the
        # same saved robots `/wiki/<name>` and the battle page's `w=`
        # checkboxes already read through `WikiRobots`, as one JSON list
        # instead of a page per robot, so client-side JS can offer them
        # without a page round trip per pick. Same gate as `/wiki/<name>`
        # and the battle form's saved-robot checkboxes: login with
        # check-in (`i`) and wiki-read (`j`). GitHub Pages has no Fossil
        # behind it, so `site/editor`'s picker there simply never reaches
        # this route and shows the bundled examples only.
        return login_required unless may_run?
        return forbidden unless wiki_visible?
        if (off = wiki.off)
          return plain("503 Service Unavailable", saved_off_note(off))
        end
        reply_json(wiki.names.map { |n| {name: n, source: wiki.source(n) || ""} }.to_json)
      else
        not_found
      end
    end

    # Why reading the saved robots failed, if this request read them. Pages
    # read them lazily (`wiki`) while being built, so `reply` and
    # `reply_json` check this and send the 500 page instead: the same
    # requests a raised error used to turn into a 500, without a raise,
    # which on wasm32 traps the instance (`src/browser.cr`).
    private def read_failure : String?
      @wiki_read ? @wiki.try(&.error) : nil
    end

    private def read_failed_page(error : String) : Nil
      plain("500 Internal Server Error", "500 Internal Server Error: saved robots: #{error}")
    end

    def reply(markdown : String, status : String = "200 OK") : Nil
      if (error = read_failure)
        return read_failed_page(error)
      end
      @out << "Status: " << status << "\r\nContent-Type: text/x-markdown\r\n\r\n" << markdown
    end

    # A redirect the browser follows right away: the address bar (and so
    # refresh and back) end up on the target URL, not the request that
    # produced it.
    def redirect(location : String) : Nil
      @out << "Status: 302 Found\r\nLocation: " << location << "\r\n\r\n"
    end

    def forbidden : Nil
      @out << "Status: 403 Forbidden\r\nContent-Type: text/html\r\n\r\n"
      # Raw HTML, which Fossil does not prefix with the repository's address.
      @out << "<p>403 Forbidden. <a href=\"" << HTML.escape(top + login_link) << "\">Log in</a> to access this resource.</p>"
    end

    def plain(status : String, text : String) : Nil
      @out << "Status: " << status << "\r\nContent-Type: text/plain\r\n\r\n" << text << "\n"
    end

    def reply_json(json : String, status : String = "200 OK") : Nil
      if (error = read_failure)
        return read_failed_page(error)
      end
      @out << "Status: " << status << "\r\nContent-Type: application/json\r\n\r\n" << json
    end

    # The API reference. Built pages are served raw (they carry their own
    # styling and script); without a build the route explains how to make one.
    def docs_redirect : Nil
      if Docs.built?
        redirect("#{form_base}/docs/index.html")
      else
        reply("# API docs not built\n\nThis binary was built without `bin/crystal-robots build-docs`; run it and rebuild. [Back](#{link_base})\n", "404 Not Found")
      end
    end

    def docs_file(path : String) : Nil
      path = "index.html" if path.empty? || path.ends_with?('/')
      if (page = Docs.page(path))
        title, fragment = page
        # text/html whose outermost element is div.fossil-doc gets the skin
        @out << "Status: 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
        @out << "<div class='fossil-doc' data-title='" << HTML.escape(title) << "'>\n" << fragment << "\n</div>\n"
      elsif (content = Docs.asset(path))
        @out << "Status: 200 OK\r\nContent-Type: " << Docs.mime(path) << "\r\n\r\n" << content
      else
        not_found
      end
    end

    def not_found : Nil
      reply("# Not found\n\nNo such page: #{inline(path)}. [Back](#{link_base})\n", "404 Not Found")
    end

    # User text inside Markdown prose or a table cell: HTML-escaped, with
    # the characters that would start markup or split a table neutralized.
    def inline(text : String) : String
      HTML.escape(text).gsub('|', "&#124;").gsub('`', "&#96;").gsub('*', "&#42;").gsub('_', "&#95;").gsub('[', "&#91;").gsub(']', "&#93;")
    end

    # User text inside a code fence: the fence is longer than any run of
    # backticks in the text, so the text cannot close it.
    def fenced(text : String, info : String = "") : String
      longest = text.scan(/`+/).max_of? { |m| m[0].size } || 0
      fence = "`" * Math.max(3, longest + 1)
      "#{fence}#{info}\n#{text.chomp}\n#{fence}\n"
    end

    def overview : String
      base = link_base
      String.build do |md|
        md << "# Crystal Robots\n\n"
        md << "Write a robot in a small subset of Crystal, watch the compiler turn it into "
        md << "tokens, then a program, then machine code, and battle it on a virtual field. "
        md << "Version `#{CrystalRobots::VERSION}`, check-in `#{CrystalRobots.checkin_short}`"
        md << ", logged in as `#{user}`" unless user.empty?
        md << ".\n\n"
        md << "## Example robots\n\n"
        md << "Each page shows the source and the parser's derivation, one line per pass.\n\n"
        EXAMPLES.each_key do |name|
          md << "- [#{name}.cr](#{base}/examples/#{name})\n"
        end
        if wiki_visible?
          md << "\n## Saved robots\n\n"
          if (note = wiki.unreadable_note)
            md << inline(note) << "\n\n"
          end
          if (off = wiki.off)
            md << saved_off_note(off) << "\n"
          elsif wiki.names.empty?
            md << (wiki.unreadable.empty? ? "None yet. " : "None could be read. ")
            md << "Create a wiki page named `robot/<name>` whose Markdown holds exactly one code block, and it appears here and in the battle picker.\n"
          else
            md << "Wiki pages named `robot/<name>` whose one code block is the robot. "
            md << "Add your own the same way, or [write one from a template](/wikiedit?name=#{URI.encode_www_form(WikiRobots::PREFIX + "mine")}).\n\n"
            md << "| Robot | What it does | |\n| --- | --- | --- |\n"
            wiki.names.each do |name|
              view = "#{base}/wiki/#{URI.encode_path_segment(name)}"
              page = "/wiki?name=#{URI.encode_www_form(WikiRobots::PREFIX + name)}"
              fight = "#{base}/battle?pick=#{URI.encode_www_form(name)}"
              md << "| [#{inline(name)}](#{view}) | #{inline(wiki.description(name))} | [page](#{page}) · [fight](#{fight}) |\n"
            end
          end
        end
        if may_run?
          md << "\n## Battle\n\n[Pick robots and fight](#{base}/battle) on the CROBOTS battlefield.\n"
          md << "\n## Parse your own\n\n"
          md << "<form method=\"post\" action=\"#{form_base}/parse\">\n"
          md << "<textarea name=\"source\" rows=\"12\" cols=\"70\">puts 2 + (1 + 2) // 2 * 4</textarea><br>\n"
          md << "<button type=\"submit\">Parse</button>\n"
          md << "</form>\n\n"
        elsif logged_in?
          md << "\n## Battle and parse\n\nRunning battles and parsing your own robots needs check-in permission (`i`) on this repository; ask the maintainer for it.\n\n"
        else
          md << "\n## Battle and parse\n\nRunning battles and parsing your own robots needs a login with check-in permission: [log in](#{login_link("")}) and this page will offer both.\n\n"
        end
        md << "\n## Editor\n\n[Build your own robot](#{EDITOR_URL}) in the browser: fork an example, get checked as you type, "
        md << "and fight it, all client-side, no server round trip.\n\n"
        # Saved robots are named only where they can enter: for a viewer who
        # can see them (tournament_entrants drops them otherwise), while
        # they are on.
        who = wiki_visible? && wiki.off.nil? ? "every saved robot and example" : "every example robot"
        md << "\n## Tournament\n\n[Pick robots and run a tournament](#{base}/tournament): #{who} can enter, pools then a bracket, one champion.\n\n"
        md << "See [docs/PARSER.md](/doc/trunk/docs/PARSER.md) for how the passes work, "
        md << "[docs/PLAN.md](/doc/trunk/docs/PLAN.md) for what comes next"
        md << (Docs.built? ? ", and the [API reference](#{base}/docs/index.html) for the robot builtins and the compiler.\n" : ".\n")
      end
    end

    def example_page(name : String, src : String) : String
      String.build do |md|
        md << "# #{inline(name)}\n\n[All examples](#{link_base})\n\n"
        md << fenced(src, "crystal") << "\n"
        md << derivation_section(src)
      end
    end

    def wiki_page(name : String, src : String) : String
      String.build do |md|
        page = "/wiki?name=#{URI.encode_www_form(WikiRobots::PREFIX + name)}"
        edit = "/wikiedit?name=#{URI.encode_www_form(WikiRobots::PREFIX + name)}"
        fight = "#{link_base}/battle?w=#{URI.encode_www_form(name)}&r=counter&r=rabbit"
        md << "# #{inline(name)}\n\n"
        md << "Saved robot from the wiki page [#{inline(WikiRobots::PREFIX + name)}](#{page}) ([edit](#{edit})). "
        md << "[Fight it against counter and rabbit](#{fight}) or [pick opponents](#{link_base}/battle?pick=#{URI.encode_www_form(name)}). [All robots](#{link_base})\n\n"
        description = wiki.description(name)
        md << inline(description) << "\n\n" unless description.empty?
        md << fenced(src, "crystal") << "\n"
        md << derivation_section(src)
      end
    end

    # The editor and the results on one page, always in this order: a
    # refresh or Back must show the same source above the same passes, so
    # the form is rendered here every time, never a results-only page.
    def parse_page(source : String) : String
      String.build do |md|
        md << "# Parse\n\n[Back](#{link_base})\n\n"
        md << "<form method=\"post\" action=\"#{form_base}/parse\">\n"
        md << "<textarea name=\"source\" rows=\"12\" cols=\"70\">" << HTML.escape(source) << "</textarea><br>\n"
        md << "<button type=\"submit\">Parse</button>\n"
        md << "</form>\n\n"
        md << RobotAPI.panel("#{link_base}/docs")
        if source.strip.empty?
          md << "Nothing to parse yet. Paste your robot above and press **Parse**.\n"
        elsif source.size > SOURCE_LIMIT
          md << "That is #{source.size} characters; the limit is #{SOURCE_LIMIT}.\n"
        else
          md << fenced(source, "crystal") << "\n"
          md << derivation_section(source)
        end
      end
    end

    # Shown wherever a saved fight can be replayed: the one change to how
    # robots run that makes an old link give a different fight.
    SHORT_CUT_NOTE = "Fights saved before December 20, 2026 (check-in f9bf47c7f9) may replay differently: since then `&&` and `||` stop early, as in Crystal, so a robot's right-hand side runs only when needed."

    WEB_CYCLE_LIMIT =  60_000_i64 # about three minutes of replay at the default pace
    WEB_CYCLE_MAX   = 500_000_i64
    # Shared with the browser-hosted `crd_battle_run` (`src/browser.cr`),
    # which draws with the same `Battle.svg_animation` this page's own
    # `svg_animation` delegates to below -- one renderer, not two.
    ROBOT_COLORS = Battle::ROBOT_COLORS
    ANIM_CPS     = Battle::ANIM_CPS
    ANIM_FRAMES  =    400 # keyframes recorded per match; SMIL interpolates between them
    ANIM_CPS_MAX = 20_000
    # A series like `crobots -m`: seeds seed, seed+1, ... with a total work cap.
    MATCHES_MAX      =          10
    SERIES_CYCLE_MAX = 600_000_i64

    # `GET /battle` without robots shows the form; with `r=` parameters it
    # runs one seeded match and renders a frame of it in Pikchr.
    def battle_page : String
      q = query
      names = q.fetch_all("r").select { |n| EXAMPLES.has_key?(n) }.first(4)
      saved = wiki_visible? ? q.fetch_all("w").select { |n| wiki.names.includes?(n) }.first(4) : [] of String
      return "" if read_failure # stop here: `reply` sends the 500 page
      pasted = pasted_source(q)
      return battle_form(q.fetch_all("pick")) if names.empty? && saved.empty? && pasted.empty?
      seed = (q["seed"]?.try(&.to_u64?) || 1_u64)
      limit = (q["limit"]?.try(&.to_i64?) || WEB_CYCLE_LIMIT).clamp(MOTION_STEP, WEB_CYCLE_MAX)
      entries = names.map { |n| {n, EXAMPLES[n]} }
      saved.each { |n| entries << {n, wiki.source(n) || "# robot/#{n} has no single code block\n"} }
      entries.unshift({"yours", pasted}) unless pasted.empty?
      entries = entries.first(4)
      entries << entries[0] if entries.size == 1 # CROBOTS clones a lone robot
      matches = (q["matches"]?.try(&.to_i?) || 1).clamp(1, MATCHES_MAX)
      if matches > 1
        allowed = Math.min(matches, (SERIES_CYCLE_MAX // limit).to_i32).clamp(1, MATCHES_MAX)
        # Seeds run seed, seed + 1, ...: the last must fit, or the sum
        # would raise (and trap on wasm32).
        if seed > UInt64::MAX - (allowed - 1)
          return "# Series\n\n[Pick again](#{link_base}/battle)\n\nSeed #{seed} is too large for #{allowed} matches: the last seed would pass #{UInt64::MAX}.\n"
        end
        return series_page(entries, names, saved, pasted, seed, limit, allowed, matches - allowed)
      end
      field = Battle::Field.new(entries, seed: seed, limit: limit, max_frames: ANIM_FRAMES)
      run_match(field)
      frame_count = field.frames.size
      frame = (q["frame"]?.try(&.to_i?) || frame_count - 1).clamp(0, frame_count - 1)
      cps = (q["cps"]?.try(&.to_i?) || ANIM_CPS).clamp(1, ANIM_CPS_MAX)
      render_battle(field, names, pasted, seed, limit, frame, cps, saved)
    end

    private MOTION_STEP = Battle::MOTION_CYCLES.to_i64

    # `picked` are saved robots to pre-check (from `pick=` links).
    def battle_form(picked : Array(String) = [] of String) : String
      String.build do |md|
        md << "# Battle\n\n[Back](#{link_base})\n\n"
        md << "Pick up to four robots. The match is deterministic for a seed, so a result page can be shared and replayed.\n\n"
        md << SHORT_CUT_NOTE << "\n\n"
        md << "<form method=\"get\" action=\"#{form_base}/battle\">\n"
        md << "<p>Built-in examples:</p>\n"
        EXAMPLES.each_key do |name|
          checked = picked.empty? && {"counter", "rabbit"}.includes?(name) ? " checked" : ""
          md << "<label><input type=\"checkbox\" name=\"r\" value=\"#{name}\"#{checked}> #{name}</label> "
          md << "<a href=\"#{form_base}/examples/#{name}\">view</a><br>\n"
        end
        if wiki_visible? && (note = wiki.unreadable_note)
          md << "<p>" << HTML.escape(note) << "</p>\n"
        end
        if wiki_visible? && (off = wiki.off)
          md << "<p>" << HTML.escape(saved_off_note(off)) << "</p>\n"
        elsif wiki_visible? && !wiki.names.empty?
          md << "<p>Saved robots (wiki pages <code>robot/&lt;name&gt;</code>):</p>\n"
          wiki.names.each do |name|
            checked = picked.includes?(name) ? " checked" : ""
            md << "<label><input type=\"checkbox\" name=\"w\" value=\"#{HTML.escape(name)}\"#{checked}> #{HTML.escape(name)}</label> "
            md << "<a href=\"#{form_base}/wiki/#{URI.encode_path_segment(name)}\">view</a><br>\n"
          end
          md << "<p>Picked a saved robot with nothing to fight? Check an example too, or it fights a copy of itself.</p>\n" unless picked.empty?
        end
        md << "<p>Or paste your own robot (it fights as <b>yours</b>):</p>\n"
        md << "<textarea name=\"src\" rows=\"10\" cols=\"70\" maxlength=\"#{PASTE_LIMIT}\"></textarea><br>\n"
        md << RobotAPI.panel("#{link_base}/docs")
        md << "<label>Seed <input type=\"number\" name=\"seed\" value=\"1\" min=\"0\"></label>\n"
        md << "<label>Cycle limit <input type=\"number\" name=\"limit\" value=\"#{WEB_CYCLE_LIMIT}\" min=\"#{MOTION_STEP}\" max=\"#{WEB_CYCLE_MAX}\"></label>\n"
        md << "<label>Replay speed, cycles per second <input type=\"number\" name=\"cps\" value=\"#{ANIM_CPS}\" min=\"1\" max=\"#{ANIM_CPS_MAX}\"></label>\n"
        md << "<label>Matches <input type=\"number\" name=\"matches\" value=\"1\" min=\"1\" max=\"#{MATCHES_MAX}\"></label> (more than one gives a score table like <code>crobots -m</code>, seeds counting up from the seed)\n"
        md << "<button type=\"submit\">Fight</button>\n</form>\n"
      end
    end

    def battle_link(names : Array(String), pasted : String, seed : UInt64, limit : Int64, frame : Int32, cps : Int32 = ANIM_CPS, saved : Array(String) = [] of String) : String
      params = names.map { |n| "r=#{n}" }
      saved.each { |n| params << "w=#{URI.encode_www_form(n)}" }
      params << "src=#{URI.encode_www_form(pasted)}" unless pasted.empty?
      "#{link_base}/battle?#{params.join("&")}&seed=#{seed}&limit=#{limit}&cps=#{cps}&frame=#{frame}"
    end

    def render_battle(field : Battle::Field, names : Array(String), pasted : String, seed : UInt64, limit : Int64, frame : Int32, cps : Int32 = ANIM_CPS, saved : Array(String) = [] of String) : String
      f = field.frames[frame]
      last = field.frames.size - 1
      seconds = (field.cycles.to_f / cps).round(1)
      String.build do |md|
        md << "# Battle: #{field.robots.map { |r| inline(r.name) }.join(" vs ")}\n\n"
        md << "[Pick again](#{link_base}/battle) · seed #{seed} · limit #{limit} · #{field.cycles} cycles run · "
        md << "replay at #{cps} cycles per second (#{seconds} s), looping\n\n"
        md << SHORT_CUT_NOTE << "\n\n"
        md << svg_animation(field, cps) << "\n\n"
        md << "## Frame #{frame + 1} of #{last + 1} (cycle #{f.cycle})\n\n"
        nav = [] of String
        nav << "[first](#{battle_link(names, pasted, seed, limit, 0, cps, saved)})" if frame > 0
        nav << "[previous](#{battle_link(names, pasted, seed, limit, frame - 1, cps, saved)})" if frame > 0
        nav << "[next](#{battle_link(names, pasted, seed, limit, frame + 1, cps, saved)})" if frame < last
        nav << "[last](#{battle_link(names, pasted, seed, limit, last, cps, saved)})" if frame < last
        md << nav.join(" · ") << "\n\n" unless nav.empty?
        md << "```pikchr\n" << pikchr_frame(f, field.frames[0..frame]) << "```\n\n"
        md << "| Robot | x | y | heading | speed | damage | scan | cannon |\n| --- | --- | --- | --- | --- | --- | --- | --- |\n"
        f.robots.each do |r|
          md << "| #{inline(r.name)} | #{r.x // Battle::CLICK} | #{r.y // Battle::CLICK} | #{r.heading} | #{r.speed} | #{r.damage}% | #{r.scan} | #{r.fired ? r.cannon : "-"} |\n"
        end
        md << "\n## Result\n\n"
        if (w = field.winner)
          md << "**Winner: #{inline(w.name)}**\n\n"
        elsif field.active.empty?
          md << "**Mutual destruction.**\n\n"
        else
          md << "**Cycle limit reached: #{field.active.map { |r| inline(r.name) }.join(", ")} survive.**\n\n"
        end
        md << "| Robot | Status | Damage | Instructions | Restarts | Note |\n| --- | --- | --- | --- | --- | --- |\n"
        field.robots.each do |r|
          status = r.error ? "failed" : (r.active ? "active" : "destroyed")
          note = r.error || r.output.first?.try { |line| "puts #{line}" } || ""
          md << "| #{inline(r.name)} | #{status} | #{r.damage}% | #{r.cycles} | #{r.restarts} | #{inline(note)} |\n"
        end
        field.robots.each do |r|
          next if r.output.empty?
          md << "\n## #{inline(r.name)} output\n\n" << fenced(r.output.first(20).join("\n"))
        end
      end
    end

    # `crobots -m`: several seeded matches and a cumulative score, each
    # match linking to its own replay.
    def series_page(entries : Array({String, String}), names : Array(String), saved : Array(String), pasted : String, seed : UInt64, limit : Int64, matches : Int32, trimmed : Int32 = 0) : String
      wins = Array(Int32).new(entries.size, 0)
      ties = Array(Int32).new(entries.size, 0)
      rows = [] of String
      matches.times do |m|
        s = seed + m
        field = Battle::Field.new(entries, seed: s, limit: limit, max_frames: 2, replay: false)
        run_match(field)
        survivors = field.active
        field.robots.each_with_index do |r, i|
          next unless r.active
          survivors.size == 1 ? (wins[i] += 1) : (ties[i] += 1)
        end
        outcome = if (w = field.winner)
                    "#{inline(w.name)} wins"
                  elsif survivors.empty?
                    "mutual destruction"
                  else
                    "limit: #{survivors.map { |r| inline(r.name) }.join(", ")} survive"
                  end
        damage = field.robots.map { |r| "#{inline(r.name)} #{r.error ? "failed" : "#{r.damage}%"}" }.join(", ")
        replay = battle_link(names, pasted, s, limit, 0, ANIM_CPS, saved)
        rows << "| #{m + 1} | #{s} | #{field.cycles} | #{outcome} | #{damage} | [replay](#{replay}) |"
      end
      String.build do |md|
        md << "# Series: #{entries.map { |(n, _)| inline(n) }.join(" vs ")}\n\n"
        md << "[Pick again](#{link_base}/battle) · #{matches} matches · seeds #{seed} to #{seed + (matches - 1)} · limit #{limit} cycles each"
        md << " · #{trimmed} more dropped to keep the series under #{SERIES_CYCLE_MAX} cycles; lower the limit for more matches" if trimmed > 0
        md << "\n\n" << SHORT_CUT_NOTE << "\n\n"
        md << "## Score\n\n| Robot | Wins | Ties |\n| --- | --- | --- |\n"
        entries.each_with_index { |(n, _), i| md << "| #{inline(n)} | #{wins[i]} | #{ties[i]} |\n" }
        md << "\n## Matches\n\n| # | Seed | Cycles | Outcome | Damage | |\n| --- | --- | --- | --- | --- | --- |\n"
        rows.each { |row| md << row << "\n" }
      end
    end

    # --- Tournament -------------------------------------------------------
    #
    # /tournament is a designer form (pick robots, an "everyone" link,
    # Start) over pools-then-bracket play (see ../tournament/tournament.cr).
    # A tournament is link-driven, GET-only and stateless like /battle: all
    # of its state — which robots, which stage, what has already been
    # decided — lives in the URL. Because playing a fight spends real
    # Battle::Field cycles, one request plays exactly one stage (the
    # pools, or one bracket round); the "run next round" link carries
    # everything already decided (serialized pools and rounds, plus the
    # seed to resume from) so earlier stages are never replayed.

    TOURNAMENT_CYCLE_LIMIT  = 30_000_i32 # a tournament is many fights, not one long replay; still enough for most pairs to decide
    TOURNAMENT_ENTRANTS_MAX =         32 # keeps pools, the bracket and the URL a sane size

    # Fossil's HTTP server reads a request line into a fixed-size buffer and
    # panics (dropping the connection) if a link is too long to fit; no
    # tournament link this app emits should ever get close, so anything
    # over this is refused in favor of a plain-word message instead of a
    # link Fossil might not be able to read back.
    TOURNAMENT_LINK_MAX_BYTES = 1800

    private def tournament_entrants(q : HTTP::Params) : Array(String)
      ex = q.fetch_all("r").select { |n| EXAMPLES.has_key?(n) }
      saved = wiki_visible? ? q.fetch_all("w").select { |n| wiki.names.includes?(n) } : [] of String
      order_entrants((ex + saved).first(TOURNAMENT_ENTRANTS_MAX), q["order"]?)
    end

    private def order_entrants(entrants : Array(String), order : String?) : Array(String)
      order == "alpha" ? entrants.sort : entrants
    end

    # `picked` are entrants to pre-check, from the "everyone" link.
    def tournament_form(picked : Array(String) = [] of String) : String
      String.build do |md|
        md << "# Tournament\n\n[Back](#{link_base})\n\n"
        md << "Pick at least 3 robots, then press **Start tournament**. Everyone in a pool fights everyone else once; "
        md << "the top finishers go into a bracket; the bracket winner is the champion.\n\n"
        all_examples = EXAMPLES.keys.to_a
        all_saved = wiki_visible? ? wiki.names : [] of String
        unless (all_examples + all_saved).empty?
          everyone = (all_examples + all_saved).map { |n| "pick=#{URI.encode_www_form(n)}" }.join("&")
          everyone_link = guarded_link("#{link_base}/tournament?#{everyone}")
          if everyone_link
            md << "[Check everyone](#{everyone_link}) if everyone is playing.\n\n"
          else
            md << "Too many robots for one link; pick them by hand.\n\n"
          end
        end
        md << "<form method=\"get\" action=\"#{form_base}/tournament\">\n"
        md << "<p>Built-in examples:</p>\n"
        all_examples.each { |name| md << big_checkbox("r", name, picked.includes?(name)) }
        if wiki_visible? && (note = wiki.unreadable_note)
          md << "<p>" << HTML.escape(note) << "</p>\n"
        end
        if wiki_visible? && (off = wiki.off)
          md << "<p>" << HTML.escape(saved_off_note(off)) << "</p>\n"
        elsif wiki_visible? && !all_saved.empty?
          md << "<p>Saved robots:</p>\n"
          all_saved.each { |name| md << big_checkbox("w", name, picked.includes?(name)) }
        end
        md << "<details><summary>More choices</summary>\n"
        md << "<label>Seed <input type=\"number\" name=\"seed\" value=\"1\" min=\"0\"></label><br>\n"
        md << "<label>Cycle limit <input type=\"number\" name=\"limit\" value=\"#{TOURNAMENT_CYCLE_LIMIT}\" min=\"#{MOTION_STEP}\" max=\"#{WEB_CYCLE_MAX}\"></label><br>\n"
        md << "<label>Entrant order <select name=\"order\"><option value=\"given\">as picked</option><option value=\"alpha\">alphabetical</option></select></label>\n"
        md << "</details>\n"
        button = "<button type=\"submit\"#{" disabled" unless may_run?} style=\"font-size:1.3em;padding:0.3em 1em;\">Start tournament</button>"
        md << "<p>#{button}</p>\n</form>\n\n"
        if !may_run? && logged_in?
          md << "Running a tournament needs check-in permission (`i`) on this repository; ask the maintainer for it.\n"
        elsif !may_run?
          md << "Running a tournament needs a login with check-in permission: [log in](#{login_link("tournament")}) and this page will offer Start.\n"
        end
      end
    end

    private def big_checkbox(param : String, name : String, checked : Bool) : String
      mark = checked ? " checked" : ""
      "<label style=\"font-size:1.25em;\"><input type=\"checkbox\" name=\"#{param}\" value=\"#{HTML.escape(name)}\" " \
      "style=\"width:1.4em;height:1.4em;vertical-align:middle;\"#{mark}> #{HTML.escape(name)}</label><br>\n"
    end

    # Drives one stage of the tournament from the URL. State is a single
    # compact `mv` (moves) string: one letter per fight attempt actually
    # played so far, in the exact order the engine played them (pools
    # first, then each bracket round) — 'a' the first-listed entrant won,
    # 'b' the second, 't' no winner. Everything else (which pairs fought,
    # who advanced, standings, seeds) is derivable from entrants + seed +
    # limit + those outcomes, by literally replaying the tournament engine
    # with a fake "fight" that pops the next letter instead of running a
    # battle — no Battle::Field cycles are spent on already-decided fights,
    # and nothing but outcomes is serialized into the URL, so even a large
    # tournament's link stays well under what Fossil's HTTP server can
    # read back. The very first request (no `mv` yet) plays the pools;
    # once the pools and every already-decided round have been replayed
    # for free, exactly one more bracket round is played live.
    def tournament_ladder(q : HTTP::Params, entrants : Array(String)) : String
      return plain_error("Pick at least 3 robots to start a tournament.") if entrants.size < 3
      if (bad = missing_source(entrants))
        return plain_error("#{inline(bad)} has no code block yet.")
      end
      seed = q["seed"]?.try(&.to_u64?) || 1_u64
      limit = (q["limit"]?.try(&.to_i32?) || TOURNAMENT_CYCLE_LIMIT).clamp(MOTION_STEP.to_i32, WEB_CYCLE_MAX.to_i32)
      order = q["order"]?
      sources = tournament_sources(entrants)

      moves = (q["mv"]? || "").chars
      if moves.empty?
        return pools_page(entrants, seed, limit, order, sources) if q["go"]?
        return tournament_link_page(entrants, seed, limit, order)
      end

      cursor = MoveCursor.new(moves)
      replay = replay_fight(cursor)
      pool_stage = Tournament.play_pools(entrants, seed, limit, replay)
      pools = pool_stage.pools
      slots, total_rounds = Tournament.bracket_plan(pool_stage.advancers)
      resume = pool_stage.resume_seed
      rounds = [] of Tournament::Round
      current = slots
      idx = 0
      while cursor.remaining? && current.size > 1
        stage = Tournament.play_bracket_round(current, resume, limit, replay, total_rounds, idx)
        rounds << stage.round
        resume = stage.resume_seed
        current = stage.next_slots
        idx += 1
      end
      return champion(entrants, limit, pools, rounds, sources) if current.size <= 1 && !rounds.empty?

      unless round_fits_budget?(current, limit)
        return plain_error("That's too many robots for one round at this cycle limit; lower the cycle limit or pick fewer robots.")
      end
      stage = Tournament.play_bracket_round(current, resume, limit, tournament_fight(sources), total_rounds, idx)
      new_moves = moves.join + moves_for_rounds([stage.round])
      rounds = rounds + [stage.round]
      if stage.final
        champion(entrants, limit, pools, rounds, sources)
      else
        round_page(entrants, seed, limit, order, pools, rounds, new_moves)
      end
    end

    # The last line of defense against a hand-edited or truncated `mv=`: a
    # tampered-but-internally-consistent outcome string replays to a
    # different, attacker-chosen champion with no further checking, because
    # `replay_fight` above trusts every letter it is handed. Before a
    # champion is shown, every BRACKET fight recorded in `rounds` is run for
    # real, from its own recorded seed, and checked against the outcome the
    # (possibly tampered) `mv=` claims; any mismatch refuses the champion.
    # Pools are trusted as recorded, not re-verified: round-robin play is
    # many more fights than the bracket for the same entrant count, and a
    # tampered pool can only change seeding going into the bracket, which
    # the bracket re-check still catches at the one outcome that matters —
    # who the link ultimately crowns.
    private def champion(entrants : Array(String), limit : Int32, pools : Array(Tournament::PoolResult), rounds : Array(Tournament::Round), sources : Hash(String, String)) : String
      bracket_outcomes_match?(rounds, limit, sources) ? champion_page(entrants, limit, pools, rounds) : tampered_page
    end

    private def bracket_outcomes_match?(rounds : Array(Tournament::Round), limit : Int32, sources : Hash(String, String)) : Bool
      fight = tournament_fight(sources)
      rounds.all? do |round|
        round.matches.all? do |match|
          match.games.all? { |game| fight.call(game.entrants, game.seed, limit) == game.winner }
        end
      end
    end

    private def tampered_page : String
      plain_error("This link was changed: its recorded outcomes don't match what replaying the bracket's own seeds actually produces, so no champion is shown.")
    end

    private def missing_source(entrants : Array(String)) : String?
      entrants.find { |n| !EXAMPLES.has_key?(n) && wiki.source(n).nil? }
    end

    private def tournament_sources(entrants : Array(String)) : Hash(String, String)
      sources = {} of String => String
      entrants.each { |n| sources[n] = EXAMPLES[n]? || wiki.source(n).not_nil! }
      sources
    end

    # Runs a match. On wasm32 it is `Field#run_stepwise`, the browser
    # build's path (src/battle/step_robot.cr): no fibers, which that target
    # doesn't run, and no raise, which traps there. Natively it stays the
    # fiber path, `Field#run`. Both share Field's physics.
    private def run_match(field : Battle::Field) : Battle::Field
      {% if flag?(:wasm32) %}
        field.run_stepwise
      {% else %}
        field.run
      {% end %}
    end

    private def tournament_fight(sources : Hash(String, String)) : Tournament::FightFn
      ->(entries : Array(String), seed : UInt64, limit : Int32) {
        battle_entries = entries.map { |n| {n, sources[n]} }
        field = Battle::Field.new(battle_entries, seed: seed, limit: limit.to_i64, max_frames: 2, replay: false)
        run_match(field)
        field.winner.try(&.name)
      }
    end

    # A position within an already-decided `mv` moves string, handed to a
    # replay `FightFn` (see below). Running past the end of the string is
    # not an error: it happens if a hand-edited or truncated URL is shorter
    # than the tournament it claims to encode, and is treated as a run of
    # no-winner fights rather than crashing the page.
    private class MoveCursor
      def initialize(@moves : Array(Char))
        @pos = 0
      end

      def remaining? : Bool
        @pos < @moves.size
      end

      def next! : Char
        c = @pos < @moves.size ? @moves[@pos] : 't'
        @pos += 1
        c
      end
    end

    # Reconstructs already-decided fights for free: pops the next letter
    # instead of running a battle, so replaying every pool and round
    # already recorded in the URL costs no Battle::Field cycles at all.
    private def replay_fight(cursor : MoveCursor) : Tournament::FightFn
      ->(entries : Array(String), seed : UInt64, limit : Int32) {
        case cursor.next!
        when 'a' then entries[0]
        when 'b' then entries[1]
        else          nil
        end
      }
    end

    private def move_char(winner : String?, entries : Array(String)) : Char
      return 't' unless winner
      winner == entries[0] ? 'a' : 'b'
    end

    # The moves for every fight attempt across the given pools, in the
    # exact order the engine played them (round-robin, then any tie-break
    # refights already appended to each pool's fight log).
    private def moves_for_pools(pools : Array(Tournament::PoolResult)) : String
      pools.flat_map(&.fights).map { |f| move_char(f.winner, f.entrants) }.join
    end

    # The moves for every fight attempt across the given bracket rounds; a
    # bye match has no games and so contributes nothing.
    private def moves_for_rounds(rounds : Array(Tournament::Round)) : String
      rounds.flat_map(&.matches).flat_map(&.games).map { |g| move_char(g.winner, g.entrants) }.join
    end

    # A fast, plain-words check on the cycles one stage is about to spend
    # (its fights at one attempt each), so a roster too big for the chosen
    # cycle limit fails immediately instead of running long. A no-winner
    # fight is refought, so the real cost can run a little higher than
    # this in the rare case several fights need it; the check is a sanity
    # gate on the common case, not a hard runtime cap.
    private def pools_fit_budget?(entrants : Array(String), limit : Int32) : Bool
      pairs = Tournament.pool_sizes(entrants.size).sum { |n| n * (n - 1) // 2 }
      pairs.to_i64 * limit <= SERIES_CYCLE_MAX
    end

    private def round_fits_budget?(slots : Array(String?), limit : Int32) : Bool
      non_bye = slots.each_slice(2).count { |pair| !pair[0].nil? && !pair[1].nil? }
      non_bye.to_i64 * 3 * limit <= SERIES_CYCLE_MAX
    end

    private def plain_error(message : String) : String
      "# Tournament\n\n[Back](#{link_base}/tournament)\n\n#{message}\n"
    end

    # Shown the instant the designer form is submitted, before any fight
    # runs: the tournament's link is the whole point of a link-driven page,
    # so a visitor gets it (to bookmark or share) without having to wait
    # for the pools to play. Revisiting this same link (without `go=1`)
    # always lands back here, not mid-tournament, so it is safe to share.
    # A link over `TOURNAMENT_LINK_MAX_BYTES` risks the request line Fossil's
    # HTTP server cannot read back (see the guard comment on the constant);
    # nil tells the caller to fall back to a plain-word message instead.
    private def guarded_link(url : String) : String?
      url.bytesize <= TOURNAMENT_LINK_MAX_BYTES ? url : nil
    end

    private def tournament_link_page(entrants : Array(String), seed : UInt64, limit : Int32, order : String?) : String
      config = tournament_config_parts(entrants, seed, limit, order).join("&")
      # The share text is a full absolute URL (copy-paste anywhere) when the
      # server configures its base (`request_origin`); otherwise only the
      # link is shown, with its path as text. The
      # Markdown link's target stays root-relative under `/ext/` so Fossil's
      # own prefixing lands it in the right place, while the Start button is
      # raw HTML, which Fossil does not rewrite, so it needs the full path.
      # Every piece is either trusted configuration (`request_origin`,
      # `form_base`) or percent-encoded (`config`), so it is safe to splice
      # straight into Markdown link text and a raw `href` with no further
      # escaping — it cannot contain a `]`, a backtick or a quote.
      share_path = "#{form_base}/tournament?#{config}"
      origin = request_origin
      share_url = origin ? "#{origin}#{share_path}" : nil
      unless guarded_link(share_url || share_path)
        return plain_error("That's too many robots for one tournament link; pick fewer robots.")
      end
      link_target = "#{link_base}/tournament?#{config}"
      start_href = "#{form_base}/tournament?#{config}&go=1"
      String.build do |md|
        md << "# Tournament\n\n[Back](#{link_base})\n\n"
        md << "Your tournament is ready with #{entrants.size} robots. Save or share this link to come back to it any time:\n\n"
        if share_url
          md << "`#{share_url}`\n\n"
          md << "[#{share_url}](#{link_target})\n\n"
        else
          # No configured base: the link itself is what to copy; the
          # browser makes it absolute, from the address it is really on.
          md << "[#{share_path}](#{link_target})\n\n"
        end
        md << SHORT_CUT_NOTE << "\n\n"
        md << "<p><a href=\"#{start_href}\"><button style=\"font-size:1.3em;padding:0.3em 1em;\">Start round 1</button></a></p>\n"
      end
    end

    private def pools_page(entrants : Array(String), seed : UInt64, limit : Int32, order : String?, sources : Hash(String, String)) : String
      unless pools_fit_budget?(entrants, limit)
        return plain_error("That's too many robots for one round at this cycle limit; lower the cycle limit or pick fewer robots.")
      end
      stage = Tournament.play_pools(entrants, seed, limit, tournament_fight(sources))
      moves = moves_for_pools(stage.pools)
      next_link = "#{link_base}/tournament?#{tournament_config_parts(entrants, seed, limit, order).join("&")}&mv=#{URI.encode_www_form(moves)}"
      render_ladder_page("The pools are done.", entrants, limit, stage.pools, [] of Tournament::Round, guarded_link(next_link))
    end

    private def round_page(entrants : Array(String), seed : UInt64, limit : Int32, order : String?, pools : Array(Tournament::PoolResult),
                           rounds : Array(Tournament::Round), moves : String) : String
      next_link = "#{link_base}/tournament?#{tournament_config_parts(entrants, seed, limit, order).join("&")}&mv=#{URI.encode_www_form(moves)}"
      render_ladder_page("The #{rounds.last.label.downcase} is done.", entrants, limit, pools, rounds, guarded_link(next_link))
    end

    private def render_ladder_page(status : String, entrants : Array(String), limit : Int32, pools : Array(Tournament::PoolResult), rounds : Array(Tournament::Round), next_link : String?) : String
      String.build do |md|
        md << "# Tournament\n\n[Back](#{link_base})\n\n"
        if next_link
          md << "#{status} [Run next round →](#{next_link})\n\n"
        else
          md << "#{status} This tournament's link would be too long to continue from here; try fewer robots or a smaller cycle limit next time.\n\n"
        end
        md << "```pikchr\n" << pikchr_ladder(pools, rounds, nil) << "```\n\n"
        pools.each_with_index { |p, i| md << render_pool(p, i, limit) }
        rounds.each { |r| md << render_round(r, limit) }
        md << "[Run next round →](#{next_link})\n" if next_link
      end
    end

    private def champion_page(entrants : Array(String), limit : Int32, pools : Array(Tournament::PoolResult), rounds : Array(Tournament::Round)) : String
      champion = rounds.last.matches.first.winner
      String.build do |md|
        md << "# 🏆 #{inline(champion)} wins the Tournament! 🏆\n\n[Back](#{link_base})\n\n"
        md << "```pikchr\n" << pikchr_trophy(champion) << "```\n\n"
        md << "```pikchr\n" << pikchr_ladder(pools, rounds, champion) << "```\n\n"
        pools.each_with_index { |p, i| md << render_pool(p, i, limit) }
        rounds.each { |r| md << render_round(r, limit) }
      end
    end

    # A fight's replay is a `/battle` link for its two entrants at its own
    # seed; the cycle limit only changes how the replay is paced, not
    # which fight it is, so any value round-trips the correct match.
    private def fight_replay_link(a : String, b : String, seed : UInt64, limit : Int32) : String
      params = [a, b].map { |n| EXAMPLES.has_key?(n) ? "r=#{n}" : "w=#{URI.encode_www_form(n)}" }
      "#{link_base}/battle?#{params.join("&")}&seed=#{seed}&limit=#{limit}"
    end

    private def render_pool(pool : Tournament::PoolResult, index : Int32, limit : Int32) : String
      String.build do |md|
        md << "### Pool #{('A'.ord + index).chr}: #{pool.entrants.map { |n| inline(n) }.join(", ")}\n\n"
        md << "| Robot | Points | Rank |\n| --- | --- | --- |\n"
        pool.standings.each { |s| md << "| #{inline(s.name)} | #{s.points} | #{s.rank} |\n" }
        md << "\n| Fight | Winner | |\n| --- | --- | --- |\n"
        pool.fights.each do |f|
          winner = f.winner ? inline(f.winner.not_nil!) : "no winner, refought"
          link = fight_replay_link(f.entrants[0], f.entrants[1], f.seed, limit)
          md << "| #{inline(f.entrants[0])} vs #{inline(f.entrants[1])} (seed #{f.seed}) | #{winner} | [replay](#{link}) |\n"
        end
        md << "\n"
      end
    end

    private def render_round(round : Tournament::Round, limit : Int32) : String
      String.build do |md|
        md << "### #{round.label}\n\n"
        round.matches.each do |m|
          a, b = m.entrants[0], m.entrants[1]
          if a.nil? || b.nil?
            md << "- **#{inline(m.winner)}** advances on a bye\n"
          else
            games = m.games.map_with_index { |g, i| "[game #{i + 1}](#{fight_replay_link(a, b, g.seed, limit)})" }.join(", ")
            md << "- #{inline(a)} vs #{inline(b)}: **#{inline(m.winner)}** wins (#{games})\n"
          end
        end
        md << "\n"
      end
    end

    private def pik_str(text : String) : String
      %("#{pikchr_text(text)}")
    end

    private def pikchr_trophy(champion : String) : String
      String.build do |pik|
        pik << "CUP: ellipse wid 1.1in ht 0.6in fill 0xFFD700 color 0xB8860B\n"
        pik << "STEM: box wid 0.16in ht 0.35in fill 0xFFD700 color 0xB8860B with .n at CUP.s\n"
        pik << "box wid 0.7in ht 0.12in fill 0xFFD700 color 0xB8860B with .n at STEM.s\n"
        pik << "text #{pik_str(champion)} big bold at CUP.n + (0,0.35in)\n"
      end
    end

    # A schematic ladder: pools left to right in one row, each completed
    # bracket round in its own row below, the champion (once known) at
    # the bottom. Rows are spaced at a fixed gap rather than hugging their
    # content, so a variable number of matches per round never overlaps
    # the row below it.
    private def pikchr_ladder(pools : Array(Tournament::PoolResult), rounds : Array(Tournament::Round), champion : String?) : String
      String.build do |pik|
        pik << "boxwid = 1.3in; boxht = 0.35in\n"
        pools.each_with_index do |pool, i|
          name = "PL#{i}"
          top = pool.standings.first?
          if i == 0
            pik << "#{name}: box #{pik_str("Pool #{('A'.ord + i).chr}")} bold fill 0xADD8E6\n"
          else
            pik << "#{name}: box #{pik_str("Pool #{('A'.ord + i).chr}")} bold fill 0xADD8E6 with .w at PL#{i - 1}.e + (0.3in,0)\n"
          end
          pik << "text #{pik_str(top ? "#{top.name} #{top.points}pt" : "-")} small with .n at #{name}.s\n"
        end
        rounds.each_with_index do |round, ri|
          gap = (ri + 1) * 1.0
          round.matches.each_with_index do |m, mi|
            name = "RD#{ri}_#{mi}"
            versus = "#{m.entrants[0] || "bye"} v #{m.entrants[1] || "bye"}"
            if mi == 0
              pik << "#{name}: box #{pik_str(round.label)} bold fill 0xFFFFCC with .n at PL0.s - (0,#{gap}in)\n"
            else
              pik << "#{name}: box #{pik_str(round.label)} bold fill 0xFFFFCC with .w at RD#{ri}_#{mi - 1}.e + (0.3in,0)\n"
            end
            pik << "text #{pik_str(versus)} small with .n at #{name}.s\n"
            pik << "text #{pik_str("winner: #{m.winner}")} small with .n at last.s\n"
          end
        end
        if champion
          gap = (rounds.size + 1) * 1.0
          pik << "CH: box #{pik_str("Champion")} bold fill 0xFFD700 with .n at PL0.s - (0,#{gap}in)\n"
          pik << "text #{pik_str(champion)} bold with .n at CH.s\n"
        end
        # Arrows: each fight's winner flows down into the next round's slot
        # (match `mi` of round `ri` feeds match `mi // 2` of round `ri + 1`,
        # the same pairing `Tournament.play_bracket` used to build it), and
        # the final's winner flows into the champion box, so the bracket
        # reads as a flow, not a grid of unconnected boxes.
        rounds.each_with_index do |round, ri|
          if (next_round = rounds[ri + 1]?)
            round.matches.each_index { |mi| pik << "arrow from RD#{ri}_#{mi}.s to RD#{ri + 1}_#{mi // 2}.n\n" }
          elsif champion
            pik << "arrow from RD#{ri}_0.s to CH.n\n"
          end
        end
      end
    end

    # --- URL state for the ladder pages ------------------------------

    # The tournament's configuration (which robots, seed, limit, order) as
    # query parts: the part of the URL that stays fixed across every stage,
    # shared by the pre-fight link page and every ladder page's own link.
    private def tournament_config_parts(entrants : Array(String), seed : UInt64, limit : Int32, order : String?) : Array(String)
      parts = [] of String
      entrants.each { |n| parts << (EXAMPLES.has_key?(n) ? "r=#{URI.encode_www_form(n)}" : "w=#{URI.encode_www_form(n)}") }
      parts << "seed=#{seed}"
      parts << "limit=#{limit}"
      parts << "order=#{URI.encode_www_form(order)}" if order
      parts
    end

    # The whole match as one SVG with native (SMIL) animation: no script,
    # so it works under Fossil's content security policy. `Battle.svg_animation`
    # (`src/battle/svg_replay.cr`) is the real implementation, shared with
    # the browser build's `crd_battle_run` (`src/browser.cr`) so there is
    # exactly one renderer for the same `Battle::Field` wherever it ran.
    def svg_animation(field : Battle::Field, cps : Int32 = ANIM_CPS) : String
      Battle.svg_animation(field, cps)
    end

    # Angles for linear interpolation: each step takes the short way round,
    # so a turn from 350 to 10 does not spin backwards through 180. See
    # `Battle.unwrap` (`src/battle/svg_replay.cr`).
    def unwrap(angles : Array(Int32)) : Array(Int32)
      Battle.unwrap(angles)
    end

    # One frame of the field as a Pikchr diagram: 4 inches for 1000 meters,
    # with each robot's trail over the frames so far.
    def pikchr_frame(f : Battle::Frame, history : Array(Battle::Frame) = [f]) : String
      scale = 4.0 / (Battle::MAX_X * Battle::CLICK)
      String.build do |pik|
        pik << "F: box wid 4 ht 4 fill 0xF4F4F0 color 0x888888\n"
        pik << "text \"1000 m\" small at F.n + (0, 0.12)\n"
        f.robots.each_with_index do |r, i|
          points = history.map { |h| h.robots[i] }.map { |s| {(s.x * scale).round(3), (s.y * scale).round(3)} }.uniq
          next if points.size < 2
          color = ROBOT_COLORS[i % ROBOT_COLORS.size]
          pik << "line thin color #{color} from F.sw + (#{points[0][0]}, #{points[0][1]})"
          points[1..].each { |(x, y)| pik << " then to F.sw + (#{x}, #{y})" }
          pik << "\n"
        end
        f.robots.each_with_index do |r, i|
          x = (r.x * scale).round(3)
          y = (r.y * scale).round(3)
          color = r.active ? ROBOT_COLORS[i % ROBOT_COLORS.size] : "0xAAAAAA"
          pik << "R#{i}: circle rad 0.07 fill #{color} color black at F.sw + (#{x}, #{y})\n"
          if r.active
            sx = (0.6 * Battle.lcos(r.scan) / 100000.0).round(3)
            sy = (0.6 * Battle.lsin(r.scan) / 100000.0).round(3)
            pik << "line from R#{i} to R#{i} + (#{sx}, #{sy}) thin dotted color #{color}\n"
            dx = (0.25 * Battle.lcos(r.heading) / 100000.0).round(3)
            dy = (0.25 * Battle.lsin(r.heading) / 100000.0).round(3)
            pik << "line from R#{i} to R#{i} + (#{dx}, #{dy}) thick color black\n"
            if r.fired
              cx = (0.2 * Battle.lcos(r.cannon) / 100000.0).round(3)
              cy = (0.2 * Battle.lsin(r.cannon) / 100000.0).round(3)
              pik << "line from R#{i} to R#{i} + (#{cx}, #{cy}) thick color red\n"
            end
          end
          label = r.active ? "#{r.name} #{r.damage}%" : "#{r.name} X"
          pik << "text \"#{pikchr_text(label)}\" small at R#{i}.n + (0, 0.12)\n"
        end
        f.missiles.each do |m|
          x = (m.x * scale).round(3)
          y = (m.y * scale).round(3)
          if m.exploding
            pik << "circle rad 0.16 thin dashed color red at F.sw + (#{x}, #{y})\n"
          else
            pik << "dot color red at F.sw + (#{x}, #{y})\n"
          end
        end
      end
    end

    # The pass-by-pass derivation, or the parse error with its location.
    # The program is parsed exactly once, under the parser's budgets; on an
    # error the passes it managed are shown, never a second unbounded run.
    DERIVATION_LINES =  60 # passes shown: the first two thirds and the last third
    DERIVATION_WIDTH = 300 # glyphs per line before an ellipsis

    def derivation_section(src : String) : String
      String.build do |md|
        md << "## Derivation\n\n"
        program = Compiler::Program.new(src)
        # `try_parse`, not `parse` with a `rescue`: on wasm32 a `raise` traps
        # the instance before any `rescue` runs (`src/browser.cr`).
        error = Compiler::Parser.try_parse(program)
        md << "**Parse error:** #{inline(error.message.to_s)}\n\n" if error
        md << "#{program.passes} passes, #{program.size} nodes.\n\n" unless error
        md << fenced(bounded_derivation(program)) if program.passes > 0
        unless error
          problems = Compiler::Checker.check(program)
          if problems.empty?
            md << "\nChecks passed: every name is defined and every call has the right number of arguments.\n"
          else
            md << "\n**Problems:**\n\n"
            problems.each { |problem| md << "- #{inline(problem.to_s)}\n" }
          end
        end
      end
    end

    # The derivation with long runs of passes and long lines elided, so the
    # page stays readable and its size bounded whatever was submitted.
    def bounded_derivation(program : Compiler::Program) : String
      lines = program.derivation.lines
      if lines.size > DERIVATION_LINES
        head = DERIVATION_LINES * 2 // 3
        tail = DERIVATION_LINES - head
        lines = lines.first(head) + ["    ... #{lines.size - DERIVATION_LINES} passes elided ..."] + lines.last(tail)
      end
      lines.map { |line| line.size > DERIVATION_WIDTH ? line[0, DERIVATION_WIDTH] + " …(#{line.size - DERIVATION_WIDTH} more)" : line }.join('\n')
    end
  end
end
