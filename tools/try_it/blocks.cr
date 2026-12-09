# TryIt::Blocks: the blog's "Try it" blocks, read from site/blog/index.html.
#
# A block is a <div class="tryit"> inside a <section class="commit" id="ID">.
# The section's commit-meta link names its commit; the block's first
# <pre><code> holds the commands and its <pre class="output"><code> the output
# they printed.
#
# Marks (invisible to readers; blog.css gives them no style):
#
#   <div class="tryit" data-needs="browser long">
#       What the block needs besides the default root (Alpine's Crystal
#       1.18.2 and Node 24, no browser): browser (Chromium on PATH), node20
#       (downloads Node 20.18 for musl x86-64), curl (A.3's wasmer installer
#       downloads with it; busybox wget lacks the options it uses), long (an hour
#       or more). A block continued from (data-after) passes its needs on.
#       No attribute means none.
#
#   <div class="tryit" data-after="c-a-3">
#       The block continues from an earlier block's state, as a reader who
#       followed that step has it (A.3's wasmer in ~/.wasmer and the shard in
#       lib/; W.1's .wasm32-wasi-libs). The runner runs that block first, in
#       the same shell and clone, and compares only this block's output.
#
#   <span class="vary">1.06</span>
#   <span class="vary" data-tol="25%">199</span>
#       A part of an output line that differs between runs. A number matches
#       any number; with data-tol (absolute, or a percentage of the shown
#       number) only a number that close. Any other text matches any text on
#       that line.
#
# A line that is exactly "..." is a cut: any number of real lines. Between
# cuts, shown lines must appear in the real output in order and next to each
# other. Before the first shown line, anything may come (git's own checkout
# messages are not shown).

module TryIt
  NEEDS = %w[browser node20 curl long]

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

  NUMBER = %q{-?[0-9][0-9,]*(?:\.[0-9]+)?}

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
    getter commands : String
    getter output : Array(Line)
    getter line_number : Int32
    # Problems found while reading this block; empty when well formed.
    getter problems : Array(String)

    def initialize(@id, @commit, @needs, @after, @commands, @output, @line_number, @problems)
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
    html.split('\n').map_with_index do |raw, i|
      pieces = [] of Piece
      rest = raw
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
      line = Line.new(pieces)
      line.text == "..." && pieces.size == 1 ? Line.new(pieces, cut: true) : line
    end
  end

  SECTION = /<section class="commit[^"]*" id="([^"]+)">/
  COMMIT  = /<p class="commit-meta">Commit <a class="commit-link" href="https:\/\/github\.com\/[^"]+\/commit\/([^"]+)"/
  TRYIT   = /<div class="tryit"([^>]*)>/

  # Every block in the page's HTML, in page order.
  def self.parse(html : String) : Array(Block)
    sections = [] of {Int32, String}
    html.scan(SECTION) { |m| sections << {m.begin(0), m[1]} }
    commits = [] of {Int32, String}
    html.scan(COMMIT) { |m| commits << {m.begin(0), m[1]} }
    blocks = [] of Block
    html.scan(TRYIT) do |m|
      at = m.begin(0)
      problems = [] of String
      line_number = html[0, at].count('\n') + 1
      section = sections.reverse.find { |start, _| start < at }
      id = section ? section[1] : "line-#{line_number}"
      problems << "not inside a commit section" unless section
      commit = commits.reverse.find { |start, _| start < at && (!section || start > section[0]) }
      sha = commit ? commit[1] : ""
      problems << "its section names no commit" unless commit
      problems << "commit #{sha} is not a full 40-character hash" unless sha.matches?(/\A[0-9a-f]{40}\z/)

      needs = [] of String
      after = nil
      attributes = m[1]
      unless attributes.matches?(/\A(?:\s+[a-z-]+="[^"]*")*\z/)
        problems << "can't read the tryit div's attributes: #{attributes.strip}"
      end
      attributes.scan(/([a-z-]+)="([^"]*)"/) do |a|
        case a[1]
        when "data-needs"
          needs = a[2].split
          needs.each { |need| problems << "data-needs names #{need.inspect}; allowed: #{NEEDS.join(", ")}" unless NEEDS.includes?(need) }
          problems << "data-needs is empty (leave it out for none)" if needs.empty?
        when "data-after"
          after = a[2]
          problems << "data-after names #{after.inspect}, not an earlier block" unless blocks.any? { |b| b.id == after }
        else
          problems << "unexpected attribute #{a[1]} on the tryit div"
        end
      end

      finish = html.index("\n</div>", at) || html.size
      body = html[at...finish]
      commands = ""
      if (c = body.match(/<pre><code>(.*?)<\/code><\/pre>/m))
        problems << "markup inside the commands" if c[1].includes?('<')
        commands = unescape(c[1], problems)
      end
      problems << "no commands" if commands.strip.empty?
      output = [] of Line
      if (o = body.match(/<pre class="output"><code>(.*?)<\/code><\/pre>/m))
        output = parse_output(o[1], problems)
      end
      problems << "no shown output" if output.reject(&.cut?).empty?
      blocks << Block.new(id, sha, needs, after, commands, output, line_number, problems)
    end
    ids = blocks.map(&.id)
    blocks.each { |b| b.problems << "id #{b.id} is used by more than one block" if ids.count(b.id) > 1 }
    blocks
  end

  # The real output as lines a terminal would show: color codes removed, carriage-return
  # overwrites applied, trailing spaces dropped, and the garbage collector's
  # "GC Warning" lines left out (the page says they are not failures).
  def self.normalize(real : String) : Array(String)
    real.gsub(/\e\[[0-9;?]*[ -\/]*[@-~]/, "").split('\n').map { |line| line.split('\r').reject(&.empty?).last? || "" }
      .map(&.rstrip)
      .reject(&.starts_with?("GC Warning:"))
  end

  # Where the shown output fails to match REAL, or nil when it matches.
  # Each run of shown lines between cuts must match consecutive real lines,
  # after the previous run's match.
  def self.compare(shown : Array(Line), real : Array(String)) : String?
    runs = [[] of {Int32, Line}]
    shown.each_with_index do |line, i|
      line.cut? ? (runs << [] of {Int32, Line}) : runs.last << {i + 1, line.as(Line)}
    end
    position = 0
    runs.each do |run|
      next if run.empty?
      found = (position..real.size - run.size).find do |start|
        run.each_with_index.all? { |(_, line), k| line.matches?(real[start + k]) }
      end
      if found
        position = found + run.size
        next
      end
      # The nearest miss: the start where most of the run matched first.
      best_start, best_count = position, -1
      (position...real.size).each do |start|
        count = run.each_with_index.take_while { |(_, line), k| start + k < real.size && line.matches?(real[start + k]) }.size
        best_start, best_count = start, count if count > best_count
      end
      best_count = {best_count, 0}.max
      shown_number, line = run[best_count]
      real_index = best_start + best_count
      if best_count == 0
        # Nothing of the run matched: show the real line that starts most
        # like the shown one.
        text = line.text
        prefix = ->(s : String) { s.each_char.zip?(text.each_char).take_while { |a, b| a == b }.size }
        real_index = (position...real.size).max_by? { |k| prefix.call(real[k]) } || position
      end
      got = real_index < real.size ? "real line #{real_index + 1}: #{real[real_index].inspect}" : "no more real lines"
      return "shown line #{shown_number}: #{line.text.inspect}\n  #{got}"
    end
    nil
  end
end
