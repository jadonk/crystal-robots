# TryIt::Blocks: the blog's "Try it" blocks, read from site/blog/index.html.
#
# A block is a <div class="tryit"> inside a <section class="commit" id="ID">.
# The section's <p class="commit-meta"> link names its commit; the block's
# <pre><code> holds the commands and its <pre class="output"><code> the output
# they printed. Elements are found by their real start and end tags.
#
# Marks (invisible to readers; blog.css gives them no style):
#
#   <div class="tryit" data-needs="browser long">
#       What the block needs besides the default root (Alpine's Crystal
#       1.18.2 and Node 24, no browser): browser (Chromium on PATH), curl (the
#       wasmer installer, run by A.3 and by the CI command's --with-wasmer,
#       downloads with it; busybox wget lacks the options it uses), wasmer (the
#       block installs wasmer 4.4.0, which has a musl build only for x86_64,
#       so elsewhere the block reports CAN'T RUN), long (runs the CI command:
#       a longer time limit), quiet (passes only on a lightly loaded machine;
#       it still runs, and a failure says to run it again when load is low).
#       No attribute means none.
#
#   <div class="tryit" data-after="c-a-3">
#       The block continues from an earlier block's state, as a reader who
#       followed that step has it (A.3's wasmer in ~/.wasmer and the shard in
#       lib/; W.1's .wasm32-wasi-libs). The runner runs that block first, in
#       the same shell and clone, and compares only this block's output. A
#       block needs what the blocks it continues from need.
#
#   <div class="tryit" data-fails>
#       Some command fails on purpose, and the output shows it (W.1's wasmer
#       trap, the older-Node parent, f499967^, 16883da's stalled browser).
#       Other blocks run under set -e and pipefail and must exit 0. A
#       data-fails block runs without them and its exit status is not
#       checked: some fail in the middle and go on, so their last command
#       succeeds.
#
#   <p class="cmd-note">Save this as <code>fetch_node.cr</code>:</p>
#   <pre class="file" data-file="fetch_node.cr"><code>...</code></pre>
#       A file the reader saves under that name before the commands that use
#       it; readers see a code block like the others. try_it writes it into
#       the clone, as shown (HTML decoded, with a final newline), just before
#       the block's commands, so a data-after chain writes each step's files
#       at that step. The name is one plain file name, unique in the block,
#       and the file comes before the commands.
#
#   <span class="vary">1.06 seconds</span>
#   <span class="vary" data-tol="25%">199</span>
#       A part of an output line that differs between runs. A number matches
#       any number; with data-tol (absolute, or a percentage of the shown
#       number) only a number that close. Any other text matches any text on
#       that line.
#
# A line that is "..." (indentation allowed) is a cut: any number of real
# lines. Between cuts, shown lines must appear in the real output in order and
# next to each other. The last shown line must be the last real line unless
# the output ends with a cut. Before the first shown line anything may come,
# because commands such as git checkout print messages the excerpts leave out.
#
# Known limits:
# - A carriage return keeps only the text after it, not a terminal's
#   overwrite (abcdef\rXY reads as XY, where a terminal shows XYcdef).
# - With several vary spans on one line, tolerances are checked against the
#   first way the line's regex splits, not every way it could.

module TryIt
  NEEDS = %w[browser curl wasmer long quiet]
  ID    = /\A[a-z0-9-]+\z/
  # A file block's name: one plain file in the checkout's top folder.
  FILE_NAME = /\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/

  # One piece of a shown output line: literal text, or a varying part.
  record Literal, text : String
  record Vary, shown : String, tol : Float64?, percent : Bool do
    def number? : Bool
      TryIt.number?(shown)
    end
  end

  alias Piece = Literal | Vary

  # A shown output line, as pieces; or a cut ("...").
  class Line
    getter pieces : Array(Piece)
    getter? cut : Bool

    def initialize(@pieces, @cut = false)
    end

    def text : String
      pieces.join { |piece| piece.is_a?(Literal) ? piece.text : piece.shown }
    end

    # The regex a real line must match in full.
    def regex : Regex
      source = pieces.join do |piece|
        case piece
        in Literal then Regex.escape(piece.text)
        in Vary    then piece.number? ? "(#{NUMBER})" : "(.*?)"
        end
      end
      Regex.new("\\A#{source}\\z")
    end

    # Whether REAL (one line, already normalized) is this line.
    def matches?(real : String) : Bool
      return false unless (match = regex.match(real))
      varies = pieces.select(Vary)
      varies.each_with_index.all? do |vary, i|
        next true unless (tol = vary.tol)
        got = TryIt.to_number(match[i + 1])
        shown = TryIt.to_number(vary.shown)
        limit = vary.percent ? shown.abs * tol / 100 : tol
        (got - shown).abs <= limit
      end
    end
  end

  # Plain digits, or comma groups of exactly three ("12,345").
  NUMBER = %q{-?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?}

  def self.number?(text : String) : Bool
    text.matches?(/\A#{NUMBER}\z/)
  end

  def self.to_number(text : String) : Float64
    text.delete(',').to_f
  end

  class Block
    getter id : String
    getter commit : String
    getter needs : Array(String)
    # The block whose state this one continues from, as a reader would.
    getter after : String?
    getter? fails : Bool
    # Files the block shows for the reader to save, as {name, text}, in page
    # order; try_it writes them into the clone before the block's commands.
    getter files : Array({String, String})
    getter commands : String
    getter output : Array(Line)
    getter line_number : Int32
    # Problems found while reading this block; empty when well formed.
    getter problems : Array(String)

    def initialize(@id, @commit, @needs, @after, @fails, @files, @commands, @output, @line_number, @problems)
    end

    def short : String
      commit[0, 7]
    end

    def needs_label : String
      needs.empty? ? "none" : needs.join(" ")
    end
  end

  ENTITIES = {"lt" => "<", "gt" => ">", "amp" => "&", "quot" => "\"", "apos" => "'"}

  # HTML text to plain text. Unknown entities are left as written and
  # reported.
  def self.unescape(html : String, problems : Array(String)? = nil) : String
    html.gsub(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-z]+);/) do |whole|
      name = $1
      if name.starts_with?("#x")
        name[2..].to_i(16).chr.to_s
      elsif name.starts_with?('#')
        name[1..].to_i.chr.to_s
      elsif (known = ENTITIES[name]?)
        known
      else
        problems << "unknown entity #{whole}" if problems
        whole
      end
    end
  end

  VARY_TAG = /<span class="vary"(?: data-tol="([^"]*)")?>([^<]*)<\/span>/

  # A shown output's HTML (inside <code>) to lines, checking its marks.
  def self.parse_output(html : String, problems : Array(String)) : Array(Line)
    lines = html.split('\n').map_with_index do |raw, i|
      pieces = [] of Piece
      # Trailing spaces are dropped here as from the real output.
      rest = raw.rstrip
      while (match = VARY_TAG.match(rest))
        before = rest[0, match.begin(0)]
        pieces << Literal.new(unescape(before, problems)) unless before.empty?
        shown = unescape(match[2], problems)
        tol = nil
        percent = false
        if (given = match[1]?)
          if (m = given.match(/\A([0-9]+(?:\.[0-9]+)?)(%?)\z/))
            tol = m[1].to_f
            percent = !m[2].empty?
          else
            problems << "output line #{i + 1}: data-tol=\"#{given}\" is not a number or percentage"
          end
          problems << "output line #{i + 1}: data-tol on \"#{shown}\", which is not a number" unless number?(shown)
        end
        problems << "output line #{i + 1}: empty vary span" if shown.empty?
        pieces << Vary.new(shown, tol, percent)
        rest = rest[match.end(0)..]
      end
      problems << "output line #{i + 1}: markup other than <span class=\"vary\">: #{rest}" if rest.includes?('<')
      pieces << Literal.new(unescape(rest, problems)) unless rest.empty?
      # And after decoding, so an escaped trailing space (&#32;) goes too.
      if (last = pieces.last?).is_a?(Literal)
        pieces[-1] = Literal.new(last.text.rstrip)
        pieces.pop if pieces.last.as(Literal).text.empty?
      end
      line = Line.new(pieces)
      line.text.strip == "..." && pieces.all?(Literal) ? Line.new(pieces, cut: true) : line
    end
    while lines.last?.try(&.text.strip.empty?)
      lines.pop
    end
    lines
  end

  # An HTML tag: its name, attributes, and where it starts and ends (byte
  # offsets: character offsets are slow in a page full of glyphs).
  record Tag, name : String, close : Bool, attributes : String, start : Int32, finish : Int32 do
    def attribute(name : String) : String?
      attributes.match(/(?:\A|\s)#{name}="([^"]*)"/).try(&.[1])
    end

    def classes : Array(String)
      (attribute("class") || "").split
    end
  end

  VOID = %w[area base br col embed hr img input link meta source track wbr]

  # Every tag in HTML, in order, skipping comments and what script and style
  # elements hold.
  def self.tags(html : String) : Array(Tag)
    tags = [] of Tag
    skip_to = nil
    html.scan(/<!--.*?-->|<(\/?)([a-zA-Z][a-zA-Z0-9]*)([^>]*)>/m) do |match|
      next unless (name = match[2]?)
      name = name.downcase
      close = !match[1].empty?
      if skip_to
        next unless close && name == skip_to
        skip_to = nil
      end
      tags << Tag.new(name, close, match[3], match.byte_begin(0), match.byte_end(0))
      skip_to = name if !close && %w[script style].includes?(name)
    end
    tags
  end

  # For each tag in TAGS, the index of the tag closing the element it opens
  # (nil for closing tags and unclosed elements), in one pass: each closing
  # tag closes the latest open element of its name.
  def self.closings(tags : Array(Tag)) : Array(Int32?)
    closings = Array(Int32?).new(tags.size, nil)
    open = Hash(String, Array(Int32)).new { |h, k| h[k] = [] of Int32 }
    tags.each_with_index do |tag, i|
      if !tag.close
        open[tag.name] << i
      elsif (start = open[tag.name].pop?)
        closings[start] = i
      end
    end
    closings
  end

  # Every block in the page's HTML, in page order.
  def self.parse(html : String) : Array(Block)
    tags = tags(html)
    closings = closings(tags)
    blocks = [] of Block
    tags.each_with_index do |tag, index|
      next unless !tag.close && tag.name == "div" && tag.classes.includes?("tryit")
      problems = [] of String
      line_number = html.byte_slice(0, tag.start).count('\n') + 1
      finish = closings[index]
      problems << "its div is never closed" unless finish
      finish ||= tags.size - 1

      # The innermost commit section holding the block.
      section = nil
      tags.each_with_index do |s, i|
        break if i >= index
        next unless !s.close && s.name == "section" && s.classes.includes?("commit")
        close = closings[i]
        section = {i, close || tags.size - 1} if close.nil? || close > index
      end
      id = "line-#{line_number}"
      sha = ""
      if section
        id = tags[section[0]].attribute("id") || id
        problems << "its section has no id" unless tags[section[0]].attribute("id")
        meta = (section[0]...section[1]).find { |i| !tags[i].close && tags[i].name == "p" && tags[i].classes.includes?("commit-meta") && (i < index || i > finish) }
        link = meta && (meta...(closings[meta] || meta)).find { |i| !tags[i].close && tags[i].name == "a" && tags[i].classes.includes?("commit-link") }
        if link && (href = tags[link].attribute("href")) && (m = href.match(/\/commit\/([^\/"]+)\z/))
          sha = m[1]
        else
          problems << "its section names no commit"
        end
      else
        problems << "not inside a commit section"
      end
      problems << "id #{id.inspect} is not lowercase letters, digits and dashes" unless id.matches?(ID)
      problems << "commit #{sha.inspect} is not a full 40-character hash" unless sha.matches?(/\A[0-9a-f]{40}\z/)

      needs = [] of String
      after = nil
      fails = false
      unless tag.attributes.matches?(/\A(?:\s+[a-z-]+(?:="[^"]*")?)*\s*\z/)
        problems << "can't read the tryit div's attributes: #{tag.attributes.strip}"
      end
      tag.attributes.scan(/([a-z-]+)(?:="([^"]*)")?/) do |a|
        case a[1]
        when "class"
          problems << "class is #{a[2]?.inspect}, not \"tryit\"" unless a[2]? == "tryit"
        when "data-needs"
          needs = (a[2]? || "").split
          needs.each { |need| problems << "data-needs names #{need.inspect}; allowed: #{NEEDS.join(", ")}" unless NEEDS.includes?(need) }
          problems << "data-needs is empty (leave it out for none)" if needs.empty?
        when "data-after"
          after = a[2]? || ""
          problems << "data-after names #{after.inspect}, not an earlier block" unless blocks.any? { |b| b.id == after }
        when "data-fails"
          problems << "data-fails takes no value" if a[2]?
          fails = true
        else
          problems << "unexpected attribute #{a[1]} on the tryit div"
        end
      end

      commands = nil
      output = nil
      files = [] of {String, String}
      (index + 1...finish).each do |i|
        pre = tags[i]
        next unless !pre.close && pre.name == "pre"
        close = closings[i] || next
        inner = html.byte_slice(pre.finish, tags[close].start - pre.finish)
        code = inner.match(/\A<code>(.*)<\/code>\z/m)
        kind = case pre.classes
               when .includes?("output") then "output"
               when .includes?("file")   then "file"
               when .empty?              then "commands"
               else                           "unknown"
               end
        problems << "a pre with class #{pre.attribute("class").inspect}" if kind == "unknown"
        problems << "its #{kind} pre does not hold exactly one <code>" unless code
        next unless code
        case kind
        when "output"
          problems << "more than one output pre" if output
          output = parse_output(code[1], problems)
        when "file"
          name = pre.attribute("data-file") || ""
          problems << "file name #{name.inspect} is not a plain relative file name" unless name.matches?(FILE_NAME)
          problems << "file #{name} is shown twice" if files.any? { |n, _| n == name }
          problems << "file #{name} comes after the commands" if commands
          problems << "markup inside file #{name}" if code[1].includes?('<')
          files << {name, unescape(code[1], problems)}
        when "commands"
          problems << "more than one commands pre" if commands
          problems << "markup inside the commands" if code[1].includes?('<')
          commands = unescape(code[1], problems)
        end
      end
      problems << "no commands" if commands.nil? || commands.strip.empty?
      problems << "no shown output" if output.nil? || output.reject(&.cut?).empty?
      blocks << Block.new(id, sha, needs, after, fails, files, commands || "", output || [] of Line, line_number, problems)
    end
    ids = blocks.map(&.id)
    blocks.each { |b| b.problems << "id #{b.id} is used by more than one block" if ids.count(b.id) > 1 }
    blocks
  end

  # BLOCK and the blocks it continues from (data-after), earliest first; or
  # why that chain can't run: a step that is unknown, malformed or repeated.
  def self.chain(block : Block, blocks : Array(Block)) : Array(Block) | String
    steps = [block]
    loop do
      step = steps.first
      return "#{step.id}: #{step.problems.join("; ")}" unless step.problems.empty?
      after = step.after || return steps
      found = blocks.find { |b| b.id == after } || return "#{step.id} continues from unknown block #{after}"
      return "#{found.id} appears twice in the chain of #{block.id}" if steps.includes?(found)
      steps.unshift(found)
    end
  end

  # The real output as lines a terminal would show: color codes removed,
  # carriage returns applied (see Known limits), trailing spaces and trailing
  # empty lines dropped, and the garbage collector's "GC Warning" lines left
  # out (the page says they are not failures).
  def self.normalize(real : String) : Array(String)
    lines = real.gsub(/\e\[[0-9;?]*[ -\/]*[@-~]/, "").split('\n')
      .map { |line| (line.split('\r').reject(&.empty?).last? || "").rstrip }
      .reject(&.starts_with?("GC Warning:"))
    while lines.last? == ""
      lines.pop
    end
    lines
  end

  # Where the shown output fails to match REAL, or nil when it matches.
  def self.compare(shown : Array(Line), real : Array(String)) : String?
    runs = [[] of {Int32, Line}]
    shown.each_with_index do |line, i|
      line.cut? ? (runs << [] of {Int32, Line}) : runs.last << {i + 1, line}
    end
    open_end = shown.last?.try(&.cut?) || false
    runs.reject!(&.empty?)
    position = 0
    runs.each_with_index do |run, r|
      last = r == runs.size - 1
      starts = (last && !open_end) ? [real.size - run.size] : (position..real.size - run.size).to_a
      found = starts.find do |start|
        start >= position && run.each_with_index.all? { |(_, line), k| line.matches?(real[start + k]) }
      end
      if found
        position = found + run.size
        next
      end
      if last && !open_end
        # The run may be there but not at the end: say what follows it.
        early = (position..real.size - run.size).find { |start| run.each_with_index.all? { |(_, line), k| line.matches?(real[start + k]) } }
        if early
          after = early + run.size
          return "the real output goes on after the last shown line (the excerpt doesn't end with ...)\n  real line #{after + 1}: #{real[after].inspect}"
        end
      end
      return miss(run, real, position)
    end
    nil
  end

  # The nearest miss for RUN in REAL from POSITION on: the shown line that
  # differs and the real line beside it.
  def self.miss(run : Array({Int32, Line}), real : Array(String), position : Int32) : String
    best_start, best_count = position, 0
    (position...real.size).each do |start|
      count = run.each_with_index.take_while { |(_, line), k| start + k < real.size && line.matches?(real[start + k]) }.size
      best_start, best_count = start, count if count > best_count
    end
    best_count = 0 if best_count >= run.size
    shown_number, line = run[best_count]
    real_index = best_start + best_count
    if best_count == 0
      # Nothing of the run matched: show the real line that starts most like
      # the shown one.
      text = line.text
      prefix = ->(s : String) { s.each_char.zip?(text.each_char).take_while { |a, b| a == b }.size }
      real_index = (position...real.size).max_by? { |k| prefix.call(real[k]) } || position
    end
    got = real_index < real.size ? "real line #{real_index + 1}: #{real[real_index].inspect}" : "no more real lines"
    "shown line #{shown_number}: #{line.text.inspect}\n  #{got}"
  end
end
