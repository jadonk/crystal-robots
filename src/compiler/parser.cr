# The progressive multipass tokenizer.
#
# Pass 0 turns the source text into a glyph string with the lexical rules.
# Every later pass applies exactly one grammar rule, a regex over glyphs, to
# the whole string: the first rule in `GRAMMAR` order that matches anywhere
# is applied to every non-overlapping match, each match collapsing to a
# single new glyph. The next pass starts again from the top of the list, so
# higher-precedence rules always win. Parsing ends when no rule matches;
# success is the single Program glyph `⏹`.
#
# See `docs/PARSER.md` for the reasoning behind the rule order and the
# lookaround guards.
module CrystalRobots::Compiler
  class Parser
    class Error < Exception
      getter line : Int32, col : Int32

      def initialize(message : String, @line : Int32, @col : Int32)
        super("#{message} at #{@line}:#{@col}")
      end
    end

    # One grammar rule: a regex over glyphs and the glyph it reduces to.
    struct Rule
      getter name : Symbol, regex : Regex, type : Type

      def initialize(@name : Symbol, @regex : Regex, @type : Type)
      end
    end

    KEYWORDS = {
      "begin" => Type::BeginKeyword, "break" => Type::BreakKeyword, "case" => Type::CaseKeyword,
      "def" => Type::DefKeyword, "do" => Type::DoKeyword, "else" => Type::ElseKeyword,
      "elsif" => Type::ElsifKeyword, "end" => Type::EndKeyword, "false" => Type::FalseKeyword,
      "for" => Type::ForKeyword, "if" => Type::IfKeyword, "in" => Type::InKeyword,
      "next" => Type::NextKeyword, "nil" => Type::NilKeyword, "require" => Type::RequireKeyword,
      "then" => Type::ThenKeyword, "true" => Type::TrueKeyword, "while" => Type::WhileKeyword,
      "until" => Type::UntilKeyword, "when" => Type::WhenKeyword, "return" => Type::ReturnKeyword,
      "main" => Type::MainKeyword, "global" => Type::GlobalKeyword,
      "damage" => Type::ZeroArgMethod, "speed" => Type::ZeroArgMethod, "loc_x" => Type::ZeroArgMethod,
      "loc_y" => Type::ZeroArgMethod, "sleep" => Type::ZeroArgMethod,
      "puts" => Type::OneArgMethod, "rand" => Type::OneArgMethod, "sqrt" => Type::OneArgMethod,
      "sin" => Type::OneArgMethod, "cos" => Type::OneArgMethod, "tan" => Type::OneArgMethod,
      "atan" => Type::OneArgMethod,
      "scan" => Type::TwoArgMethod, "cannon" => Type::TwoArgMethod, "drive" => Type::TwoArgMethod,
    }

    OPERATORS = {
      "==" => Type::EqOperator, "!=" => Type::NeOperator, "<=" => Type::LeOperator,
      ">=" => Type::GeOperator, "&&" => Type::AndOperator, "||" => Type::OrOperator,
      "+=" => Type::AddAssign, "-=" => Type::SubAssign, "*=" => Type::MulAssign,
      "%=" => Type::ModAssign, "//" => Type::FloorDivOperator,
      "+" => Type::AddOperator, "-" => Type::SubOperator, "*" => Type::MulOperator,
      "/" => Type::DivOperator, "%" => Type::ModOperator, "<" => Type::LtOperator,
      ">" => Type::GtOperator,
      "^" => Type::XorOperator, "=" => Type::Assign, "(" => Type::OpenParen,
      ")" => Type::CloseParen, "," => Type::Comma,
    }

    # Pass 0 rules, tried in order at the current text position. A nil type
    # drops the match. Operators and words are looked up in the tables.
    # Each anchored at the match's start offset (\G): the lexer matches in
    # place, `regex.match_at_byte_index(text, byte)`, instead of copying the rest of the
    # source for every token (quadratic; 26 MiB of copies for a robot of
    # 10,000 characters, which on wasm32 are never freed).
    # Single & and | aren't robot operators. They were once spellings of && and
    # ||, but in Crystal they work on bits (6 & 3 is 2), so a robot using them
    # would read differently as Crystal. Each names the operator to use.
    # `Globals.name` is the global `name`, written as Crystal needs it inside
    # a def or a block: there a bare `name = …` makes a new local in Crystal
    # (src/prelude.cr's `global` gives each global a Globals.name and
    # Globals.name=). The lexer makes it the identifier `name`, so the engines
    # read and write the global exactly as they do for a bare `name`;
    # check_globals refuses one that names no global, or that a def's
    # parameter of the same name would hide.
    EXPLICIT = "Globals."
    SINGLE   = {"&" => {"&&", "and"}, "|" => {"||", "or"}}

    LEXICAL = [
      {/\G#[^\n]*/, nil},
      {/\G[ \t\r]+/, nil},
      {/\G(\n|;)+/, Type::Newline},
      {/\G"[^"]*"/, Type::String},
      {/\G[0-9]+/, Type::Number},
      {/\G(==|!=|<=|>=|&&|\|\||\+=|-=|\*=|%=|\/\/|[-+*\/%<>=&|^(),])/, Type::Invalid},
      {/\GGlobals\.[A-Za-z_][A-Za-z0-9_]*/, Type::Identifier},
      {/\G[A-Za-z_][A-Za-z0-9_]*/, Type::Identifier},
    ]

    # Anything that is already a value: number, string, expression, identifier.
    V = "[№🐍😑𝑥]"

    # Infix operator glyphs by precedence level, tightest first.
    MULOPS = "⊗／⊘％"
    ADDOPS = "⊕⊖"
    CMPOPS = "≺≻≼≽"
    EQOPS  = "≟≠"
    ANDOPS = "∧"
    OROPS  = "∨⊻"

    # An infix rule at level L reduces `V op V` only when the left operand is
    # not preceded by an operator of level <= L (that operand belongs to the
    # earlier operator, giving left associativity) and the right operand is
    # not followed by an operator of level < L (that operand belongs to the
    # tighter operator).
    def self.infix(ops : String, higher : String) : Regex
      ahead = higher.empty? ? "" : "(?![#{higher}])"
      Regex.new("(?<![#{higher}#{ops}])#{V}[#{ops}]#{V}#{ahead}")
    end

    # Grammar rules in priority order. Each pass applies the FIRST rule in
    # this list that matches anywhere, to every non-overlapping match.
    GRAMMAR = [
      # headers first: a def or main header must never be read as a call
      Rule.new(:main_head, /🏁⟮🐍⟯🔖⏎/, Type::MainHead),
      Rule.new(:def_head, /🔕𝑥(⟮(𝑥(，𝑥)*)?⟯)?⏎/, Type::DefHead),
      Rule.new(:global, /🌐⟮𝑥，#{V}⟯⏎/, Type::Statement),
      # values
      Rule.new(:literal, /[🔢🔚]/, Type::Expression),
      Rule.new(:call0, /∉/, Type::Expression),
      Rule.new(:call, /𝑥⟮(#{V}(，#{V})*)?⟯/, Type::Expression),
      Rule.new(:call1, /∊⟮#{V}⟯/, Type::Expression),
      Rule.new(:call2, /∋⟮#{V}，#{V}⟯/, Type::Expression),
      Rule.new(:paren, /⟮#{V}⟯/, Type::Expression),
      Rule.new(:neg, /(?<![№🐍😑𝑥⟯])⊖#{V}/, Type::Expression),
      # infix, tightest first
      Rule.new(:mul, infix(MULOPS, ""), Type::Expression),
      Rule.new(:add, infix(ADDOPS, MULOPS), Type::Expression),
      Rule.new(:cmp, infix(CMPOPS, MULOPS + ADDOPS), Type::Expression),
      Rule.new(:eq, infix(EQOPS, MULOPS + ADDOPS + CMPOPS), Type::Expression),
      Rule.new(:and, infix(ANDOPS, MULOPS + ADDOPS + CMPOPS + EQOPS), Type::Expression),
      Rule.new(:or, infix(OROPS, MULOPS + ADDOPS + CMPOPS + EQOPS + ANDOPS), Type::Expression),
      # command calls without parentheses bind loosest of all expressions
      Rule.new(:command1, /∊#{V}(?=[⏎⟯，])/, Type::Expression),
      Rule.new(:command2, /∋#{V}，#{V}(?=[⏎⟯，])/, Type::Expression),
      # assignment is right associative: only once the value is complete
      Rule.new(:assign, /𝑥＝#{V}(?=[⏎⟯，])/, Type::Expression),
      Rule.new(:opassign, /𝑥[➕➖✖⁒]#{V}(?=[⏎⟯，])/, Type::Expression),
      # block headers
      Rule.new(:if_head, /🔜#{V}⏎/, Type::IfHead),
      Rule.new(:elsif_head, /🔘#{V}⏎/, Type::ElsifHead),
      Rule.new(:while_head, /🔣#{V}⏎/, Type::WhileHead),
      Rule.new(:until_head, /🔂#{V}⏎/, Type::UntilHead),
      Rule.new(:case_head, /🔔#{V}⏎/, Type::CaseHead),
      Rule.new(:when_head, /🔶#{V}⏎/, Type::WhenHead),
      # simple statements
      Rule.new(:return, /↩#{V}?⏎/, Type::Statement),
      Rule.new(:break, /🔓⏎/, Type::Statement),
      Rule.new(:exprstmt, /#{V}⏎/, Type::Statement),
      # blocks reduce only once their body is entirely statements
      Rule.new(:if, /🅸❢*(🅴❢*)*(🔗⏎❢*)?🔙⏎/, Type::Statement),
      Rule.new(:while, /🆆❢*🔙⏎/, Type::Statement),
      Rule.new(:until, /🆄❢*🔙⏎/, Type::Statement),
      Rule.new(:case, /🅲(🆂❢*)+(🔗⏎❢*)?🔙⏎/, Type::Statement),
      Rule.new(:def, /🅳❢*🔙⏎/, Type::Statement),
      Rule.new(:main, /🅼❢*🔙⏎/, Type::Statement),
      Rule.new(:program, /\A❢+\z/, Type::Program),
    ]

    property program : Program

    # Parse `src` completely. Raises `Parser::Error` with a source location
    # when the text cannot be reduced to a program.
    def initialize(src : String = "")
      @program = Program.new(src)
      Parser.parse(@program)
    end

    # Work budgets. Every pass re-emits the glyphs it did not reduce, so the
    # total number of glyphs emitted is the parser's cost; a long operator
    # chain reduces one glyph per pass and would otherwise cost the square of
    # its length. CROBOTS capped a robot at 1000 machine instructions; two
    # million glyphs is a few hundred passes over a robot several times the
    # size of the largest example, and well under a second of work.
    class_property max_passes = 20_000
    class_property max_glyphs = 2_000_000

    # Raises `Error` on a bad source; `try_parse` is the same logic without
    # the raise, for callers -- `wasm32-unknown-wasi` battles among them,
    # see `src/battle/step_robot.cr` -- that cannot let one bad robot's
    # `raise` take the whole call down with it (Crystal has no working
    # exception handling on that target at all: a `raise`, even rescued in
    # the very same function, traps the module instead of unwinding).
    def self.parse(p : Program) : Program
      if (err = try_parse(p))
        raise err
      end
      p
    end

    # `parse`'s logic, returning the `Error` instead of raising it (or
    # `nil` on success) so a caller can report it as data.
    def self.try_parse(p : Program) : Error?
      if (err = try_lex(p))
        return err
      end
      if p.current.empty?
        # an empty source is an empty program
        idx = p.push(Type::Program, p.source.size, 0, 1, :program)
        p.add_pass([idx], :program)
        return nil
      end
      while reduce_once(p)
        # a budget error points at the parser's most recent reduction
        if p.passes > max_passes
          line, col = p.location(p.size - 1)
          return Error.new("Program needs more than #{max_passes} passes", line, col)
        end
        if p.emitted > max_glyphs
          line, col = p.location(p.size - 1)
          return Error.new("Program is too large to parse (more than #{max_glyphs} glyphs of work)", line, col)
        end
      end
      unless p.parsed?
        bad = p.current.find { |i| p.type(i) != Type::Statement } || p.current[0]
        line, col = p.location(bad)
        return Error.new("Cannot reduce #{p.type(bad).glyph} (#{p.type(bad)}) in #{p}", line, col)
      end
      check_short_cut(p) || check_global_writes(p) || check_globals(p)
    end

    # && and || stop early, so an assignment on their right side may not run;
    # the engines then disagree on the variable (an error in the interpreter
    # and the step-by-step web-assembly build, but 0 in the ordinary
    # web-assembly build, which sets every variable up in advance).
    # So it's refused, with a way to write it that runs the same everywhere.
    def self.check_short_cut(p : Program) : Error?
      p.ast.each_with_index do |n, i|
        next unless {:and, :or}.includes?(n.rule)
        next if p.type(p.children(i)[1]) == Type::XorOperator
        right = p.children(i)[2]
        if (bad = subtree(p, right).find { |k| {:assign, :opassign}.includes?(p.node(k).rule) })
          line, col = p.line_col(leaves(p, bad).first.try { |k| p.node(k).start } || 0)
          return Error.new("an assignment on the right of && or || runs only sometimes, and the robot engines would then disagree about the variable; put it on its own line", line, col)
        end
      end
      nil
    end

    # A bare `name = …` (or +=) to a global the robot declares: inside a def or
    # block, Crystal makes a new local there instead, so the global wouldn't
    # change when the robot is read as Crystal; at the top level the engines
    # make a separate value. Either way it's refused, naming the form to use.
    def self.check_global_writes(p : Program) : Error?
      top = p.children(p.root)
      declared = top.select { |s| p.node(s).rule == :global }.map { |s| p.lexeme(p.children(s)[2]) }.to_set
      return nil if declared.empty?
      parent = {} of Int32 => Int32
      p.ast.each_with_index do |n, i|
        next if n.level == 0
        p.children(i).each { |k| parent[k] = i }
      end
      p.ast.each_with_index do |n, i|
        next unless {:assign, :opassign}.includes?(n.rule)
        target = p.children(i)[0]
        name = p.lexeme(target)
        next unless declared.includes?(name) && !p.explicit_globals.includes?(target)
        k = parent[i]?
        inside = false
        while k
          if {:def, :main}.includes?(p.node(k).rule)
            inside = true
            break
          end
          k = parent[k]?
        end
        line, col = p.line_col(p.node(target).start)
        if inside
          return Error.new("#{name} is a global: write Globals.#{name} to change it here (in Crystal, a bare #{name} here is a new local)", line, col)
        else
          return Error.new("#{name} is a global: give its starting value in global(#{name}, …), not a top-level assignment", line, col)
        end
      end
      nil
    end

    # Node `i` and every node under it.
    private def self.subtree(p : Program, i : Int32) : Array(Int32)
      return [i] if p.node(i).level == 0
      [i] + p.children(i).flat_map { |k| subtree(p, k) }
    end

    # Each `Globals.name` must be a plain read or write of a global the program
    # declares at its top level with `global(name, …)` (a declaration inside a
    # def or block is a local in the web-assembly build). It may not:
    # - be the name in a `global(…)`, a `def` or a call (none of those is the
    #   global);
    # - be written at the top level, where the interpreter makes an assignment
    #   a constant: the global's value goes in its `global(name, value)`;
    # - sit in a def, the innermost one around it, that has a parameter of the
    #   same name: the engines look in the def first, so the parameter is used.
    def self.check_globals(p : Program) : Error?
      return nil if p.explicit_globals.empty?
      parent = {} of Int32 => Int32
      p.ast.each_with_index do |n, i|
        next if n.level == 0
        p.children(i).each { |k| parent[k] = i }
      end
      top = p.children(p.root)
      # Each top-level global's name, with the text offset of its declaration:
      # Globals.name must come after it, as the interpreter runs top-level
      # statements in order (before it, the name could still be a function).
      declared = {} of String => Int32
      top.each do |s|
        next unless p.node(s).rule == :global
        # where the whole declaration ends, so its own starting value can't
        # read it (that runs before the global exists)
        declared[p.lexeme(p.children(s)[2])] ||= leaves(p, s).max_of { |k| p.node(k).start }
      end
      # A def with a global's name would make Globals.name a call somewhere the
      # global isn't set yet, and a starting value that calls the robot's own
      # functions can read a global before it exists; the engines disagree on
      # both. So neither is allowed in a robot that uses Globals.name.
      p.ast.each_with_index do |n, i|
        if n.rule == :def
          head = p.children(i)[0]
          fn = p.children(head).find { |c| p.type(c) == Type::Identifier }
          if fn && declared.has_key?(p.lexeme(fn)) && !p.explicit_globals.includes?(fn)
            line, col = p.line_col(p.node(fn).start)
            return Error.new("def #{p.lexeme(fn)} has the same name as the global #{p.lexeme(fn)}; rename one of them", line, col)
          end
        end
      end
      # Top-level lines run in order, and the engines disagree when a global is
      # read before its line has run. So a global's starting value may use only
      # numbers, builtins and globals declared before it; and no line before a
      # global's declaration may call one of the robot's functions. (main's body
      # runs after every top-level line, wherever main is written.)
      functions = p.ast.each_index.select { |i| p.node(i).rule == :def }.map { |i|
        head = p.children(i)[0]
        p.lexeme(p.children(head).find { |c| p.type(c) == Type::Identifier }.not_nil!)
      }.to_set
      # Every global(…) at the top level: one inside a block or def is a global
      # only in some of the engines (the web-assembly build refuses or makes it
      # local), and could give a function's name a second meaning.
      p.ast.each_with_index do |n, i|
        next unless n.rule == :global && !top.includes?(i)
        name_node = p.children(i)[2]
        line, col = p.line_col(leaves(p, i).first.try { |k| p.node(k).start } || 0)
        return Error.new("global(#{p.lexeme(name_node)}, …) is inside a block or def; declare every global at the top level", line, col)
      end
      # A name both a function and a top-level value is read as the value in
      # some places and called in others; refuse it, so a function's name in a
      # top-level line is always a call.
      p.ast.each_with_index do |n, i|
        next unless {:assign, :opassign}.includes?(n.rule)
        target = p.children(i)[0]
        next unless functions.includes?(p.lexeme(target)) && !p.explicit_globals.includes?(target)
        line, col = p.line_col(p.node(target).start)
        return Error.new("#{p.lexeme(target)} is both a function and a value; rename one of them", line, col)
      end
      last_global = top.select { |s| p.node(s).rule == :global }.max_of? { |s| leaves(p, s).first.try { |k| p.node(k).start } || 0 } || 0
      seen = Set(String).new
      top.each do |s|
        rule = p.node(s).rule
        first = leaves(p, s).first
        if rule == :global
          name = p.lexeme(p.children(s)[2])
          value = p.children(s)[4]
          if (bad = leaves(p, value).find { |k| p.type(k) == Type::Identifier && !seen.includes?(p.lexeme(k)) })
            explicit = p.explicit_globals.includes?(bad)
            line, col = p.line_col(p.node(bad).start - (explicit ? EXPLICIT.size : 0))
            return Error.new("global #{name}'s starting value uses #{explicit ? EXPLICIT : ""}#{p.lexeme(bad)}; start it from numbers, builtins or globals declared above it", line, col)
          end
          seen << name
        elsif !{:def, :main}.includes?(rule) && p.node(first).start < last_global
          # a function's name here is a call: f(…) or a bare f (no value can
          # share its name, above)
          if (call = leaves(p, s).find { |k| p.type(k) == Type::Identifier && functions.includes?(p.lexeme(k)) && !p.explicit_globals.includes?(k) })
            line, col = p.line_col(p.node(call).start)
            return Error.new("this line calls #{p.lexeme(call)} before a global(…) line below it has run; put every global(…) line first", line, col)
          end
        end
      end # A top-level `name = …` beside global(name, …) makes a constant the
      # interpreter finds first, hiding the global from Globals.name.
      # Every assignment outside a def or block, however nested (y = x = 7).
      p.ast.each_with_index do |n, i|
        next unless {:assign, :opassign}.includes?(n.rule)
        k = parent[i]?
        inside = false
        while k
          if {:def, :main}.includes?(p.node(k).rule)
            inside = true
            break
          end
          k = parent[k]?
        end
        next if inside
        target = p.children(i)[0]
        name = p.lexeme(target)
        next unless declared.has_key?(name) && !p.explicit_globals.includes?(target)
        line, col = p.line_col(p.node(target).start)
        return Error.new("#{name} is a global: give its starting value in global(#{name}, …), not a top-level assignment", line, col)
      end
      # each def's name and parameters, worked out once
      signature = {} of Int32 => {String, Set(String)}
      p.explicit_globals.each do |ref|
        name = p.value(ref)
        # Only computed for an error: line_col scans the text before it.
        at = p.node(ref).start - EXPLICIT.size
        up = parent[ref]?
        where = up ? p.node(up).rule : :program
        if where == :def_head || ({:global, :call}.includes?(where) && p.children(up.not_nil!)[where == :global ? 2 : 0] == ref)
          line, col = p.line_col(at)
          return Error.new("Globals.#{name} can only be read or assigned, not used as a #{where == :call ? "function" : where == :global ? "declaration's" : "def's"} name", line, col)
        end
        enclosing = nil
        k = up
        while k
          if {:def, :main}.includes?(p.node(k).rule)
            enclosing = k
            break
          end
          k = parent[k]?
        end
        # A top-level line runs where it stands, so the global's line must be
        # above it; main and defs run later (a call before the global's line is
        # refused above), so there the declaration may be anywhere at the top.
        declared_at = declared[name]?
        unless declared_at && (enclosing || declared_at < at)
          line, col = p.line_col(at)
          return Error.new("Globals.#{name} names no global: declare it at the top level with global(#{name}, …) before it is used", line, col)
        end
        written = {:assign, :opassign}.includes?(where) && p.children(up.not_nil!)[0] == ref
        if written && enclosing.nil?
          line, col = p.line_col(at)
          return Error.new("Globals.#{name} is written at the top level, where the robot engines would set a separate value, not the global (Crystal sets the global); give the starting value in global(#{name}, …) instead", line, col)
        end
        if enclosing && p.node(enclosing).rule == :def
          fn, params = signature[enclosing] ||= begin
            ids = p.children(p.children(enclosing)[0]).select { |c| p.type(c) == Type::Identifier }
            {p.lexeme(ids[0]), ids[1..].map { |c| p.lexeme(c) }.to_set}
          end
          if params.includes?(name)
            line, col = p.line_col(at)
            return Error.new("Globals.#{name}: #{name} is also a parameter of def #{fn}, and the robot engines would read the parameter, not the global (Crystal reads the global); rename the parameter", line, col)
          end
        end
      end
      nil
    end

    # The level 0 nodes under node `i`, in order.
    private def self.leaves(p : Program, i : Int32) : Array(Int32)
      return [i] if p.node(i).level == 0
      p.children(i).flat_map { |k| leaves(p, k) }
    end

    # Pass 0. Returns the glyph string.
    def self.lex(p : Program) : String
      if (err = try_lex(p))
        raise err
      end
      p.to_s
    end

    # `lex`'s logic, returning the `Error` instead of raising it.
    def self.try_lex(p : Program) : Error?
      text = p.text
      layer = [] of Int32
      pos = 0  # in characters: node positions and error columns
      byte = 0 # the same place in bytes: where to match, with no scan from the start
      while byte < text.bytesize
        matched = false
        LEXICAL.each do |(regex, type)|
          m = regex.match_at_byte_index(text, byte)
          next unless m
          matched = true
          lexeme = m[0]
          t = type
          if t == Type::Invalid
            if (instead = SINGLE[lexeme]?)
              line, col = p.line_col(pos)
              return Error.new("#{lexeme} isn't a robot operator: use #{instead[0]} for logical #{instead[1]} (in Crystal, #{lexeme} works on bits)", line, col)
            end
            if lexeme == "/"
              # Robots divide whole numbers only; in Crystal / gives a fraction.
              line, col = p.line_col(pos)
              return Error.new("/ isn't a robot operator: use // for whole-number division (in Crystal, / gives a fraction)", line, col)
            end
            t = OPERATORS[lexeme]
          elsif t == Type::Identifier && lexeme.starts_with?(EXPLICIT)
            idx = p.push(Type::Identifier, pos + EXPLICIT.size, lexeme.size - EXPLICIT.size, 0, :lex)
            layer << idx
            p.explicit_globals << idx
            pos += lexeme.size
            byte += lexeme.bytesize
            break
          elsif t == Type::Identifier
            t = KEYWORDS.fetch(lexeme, Type::Identifier)
          end
          if t && !(t == Type::Newline && (layer.empty? || p.type(layer.last) == Type::Newline))
            layer << p.push(t, pos, lexeme.size, 0, :lex)
          end
          pos += lexeme.size
          byte += lexeme.bytesize
          break
        end
        unless matched
          line, col = p.line_col(pos)
          return Error.new("Unexpected character #{text[pos].inspect}", line, col)
        end
      end
      # end of input terminates the last statement
      unless layer.empty? || p.type(layer.last) == Type::Newline
        layer << p.push(Type::Newline, text.size, 0, 0, :lex)
      end
      p.add_pass(layer, :lex)
      nil
    end

    # One reduction pass. Returns false when no rule matches.
    def self.reduce_once(p : Program) : Bool
      layer = p.current
      s = p.glyphs(layer)
      base = p.pass.last
      level = p.passes
      GRAMMAR.each do |rule|
        matches = s.scan(rule.regex)
        next if matches.empty?
        next_layer = [] of Int32
        cursor = 0
        matches.each do |m|
          b = m.begin(0)
          len = m[0].size
          (cursor...b).each { |i| next_layer << layer[i] }
          next_layer << p.push(rule.type, base + b, len, level, rule.name)
          cursor = b + len
        end
        (cursor...layer.size).each { |i| next_layer << layer[i] }
        p.add_pass(next_layer, rule.name)
        return true
      end
      false
    end
  end
end
