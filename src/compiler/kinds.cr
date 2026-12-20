# What kind of value each expression gives, checked before a robot runs, so
# that robots mean what Crystal means (docs/PLAN.md, the true/false item).
#
# Crystal has true/false values of their own; robots store them as 1 and 0.
# That stays exact only if true/false and numbers never meet, so this refuses
# every place they would: a condition that isn't true/false (Crystal counts 0
# as true), && or || on numbers, == between a number and true/false,
# arithmetic or ordering on true/false, a variable or function that would hold
# both. It also refuses using what gives no value (puts, sleep, drive, a
# function whose last statement is a loop or an if with no else), where
# robots would quietly use 0 and Crystal has nil.
#
# Each function's result is worked out the first time it is needed, so a
# function may call one written below it, as Crystal allows; a recursion
# that never reaches a value is refused. Function inputs hold numbers.
module CrystalRobots::Compiler
  class Kinds
    enum Kind
      Number
      Bool
      Str
      None    # no usable value
      Pending # a recursive call not yet worked out
    end

    # Builtins that give no value.
    NO_VALUE = {"puts", "sleep", "drive"}

    def self.check(program : Program, problems : Array(Checker::Problem)) : Nil
      new(program, problems).run
    end

    def initialize(@program : Program, @problems : Array(Checker::Problem))
      @defs = {} of String => Int32
      @results = {} of String => Kind
      @working = Set(String).new
      @unsettled = Set(String).new
      @globals = {} of String => Kind
      @constants = {} of String => Kind
    end

    def run : Nil
      top = @program.children(@program.root)
      top.each do |s|
        next unless @program[s].rule == :def
        @defs[@program.lexeme(ids(@program.arg(s, 0))[0])] = s
      end
      # top-level lines in order: constants and globals take their kinds there
      top.each do |s|
        case @program[s].rule
        when :global
          name = @program.lexeme(@program.children(s)[2])
          @globals[name] ||= value(@program.children(s)[4], {} of String => Kind)
        when :def, :main
        else
          statement(s, @constants) # a top-level assignment is a constant
        end
      end
      @defs.each_key { |name| result(name) }
      top.each { |s| body(body_of(s), {} of String => Kind) if @program[s].rule == :main }
    end

    # ---- functions ---------------------------------------------------------

    # A function's result kind, worked out once.
    private def result(name : String) : Kind
      if (known = @results[name]?)
        return known
      end
      return Kind::Pending if @working.includes?(name)
      d = @defs[name]
      @working << name
      locals = {} of String => Kind
      ids(@program.arg(d, 0))[1..].each { |p| locals[@program.lexeme(p)] = Kind::Number }
      returns = [] of {Kind, Int32}
      implicit = body(body_of(d), locals, returns)
      kinds = returns.map(&.[0])
      kinds << implicit unless implicit.nil?
      settled = kinds.reject(Kind::Pending).uniq
      kind = if settled.empty?
               @unsettled << name
               Kind::None
             elsif settled.includes?(Kind::None)
               Kind::None
             elsif settled.size > 1
               problem("def #{name} gives #{settled.map { |k| describe(k) }.join(" in one place and ")} in another", d)
               Kind::Pending # already refused: no repeats where it's used
             else
               settled[0]
             end
      @working.delete(name)
      @results[name] = kind
    end

    # ---- statements --------------------------------------------------------

    # Checks a list of statements; answers the kind its last statement leaves
    # as the function's result, or nil when every path has returned.
    private def body(stmts : Array(Int32), locals : Hash(String, Kind), returns = [] of {Kind, Int32}) : Kind?
      last = Kind::None.as(Kind?)
      stmts.each do |s|
        here = statement(s, locals, returns)
        last = here unless last.nil? # after a return, nothing more runs
      end
      last
    end

    private def statement(s : Int32, locals : Hash(String, Kind), returns = [] of {Kind, Int32}) : Kind?
      case @program[s].rule
      when :exprstmt
        kind(@program.arg(s, 0), locals)
      when :return
        kids = @program.children(s)
        returns << {kids.size > 2 ? value(kids[1], locals) : Kind::None, s}
        nil
      when :if
        branches(s, locals, returns, Type::IfHead, Type::ElsifHead) { |cond| condition(cond, locals) }
      when :case
        subject = value(@program.arg(@program.arg(s, 0), 1), locals)
        branches(s, locals, returns, Type::CaseHead, Type::WhenHead) do |w|
          k = value(w, locals)
          problem("this when compares #{describe(k)} with a case on #{describe(subject)}", w) unless k == subject || k == Kind::Pending || subject == Kind::Pending
        end
      when :while, :until
        condition(@program.arg(@program.arg(s, 0), 1), locals)
        body(body_of(s), locals, returns)
        Kind::None
      else
        Kind::None
      end
    end

    # An if or case: each arm's last statement; no else means no value.
    private def branches(s : Int32, locals, returns, head : Type, arm : Type, & : Int32 -> _) : Kind?
      arms = [] of Array(Int32)
      has_else = false
      @program.children(s).each do |k|
        case @program.type(k)
        when head, arm
          yield @program.arg(k, 1) unless @program.type(k) == Type::CaseHead
          arms << [] of Int32 unless @program.type(k) == Type::CaseHead
        when Type::ElseKeyword
          has_else = true
          arms << [] of Int32
        when Type::Statement
          arms.last << k unless arms.empty?
        end
      end
      results = arms.map { |a| body(a, locals, returns) }
      results << Kind::None unless has_else
      open = results.compact
      return nil if open.empty?
      kinds = open.reject(Kind::Pending).uniq
      kinds.size == 1 ? kinds[0] : (kinds.empty? ? Kind::Pending : Kind::None)
    end

    private def condition(c : Int32, locals) : Nil
      k = value(c, locals)
      return if k == Kind::Bool || k == Kind::Pending
      problem(k == Kind::Number ? "a condition must be true or false; compare the number (for example x != 0), since Crystal counts 0 as true" : "a condition must be true or false, not #{describe(k)}", c)
    end

    # ---- expressions -------------------------------------------------------

    # An expression whose value is used: refuses one that gives none.
    private def value(i : Int32, locals) : Kind
      k = kind(i, locals)
      if k == Kind::None
        name = what(i)
        if @unsettled.includes?(name)
          problem("def #{name} only calls itself and never gives a value it can settle on", @defs[name])
        else
          problem("#{name} gives no value, so it can't be used as one here", i)
        end
      end
      k
    end

    private def kind(i : Int32, locals : Hash(String, Kind)) : Kind
      n = @program[i]
      case n.rule
      when :lex
        case n.type
        when Type::Number     then Kind::Number
        when Type::String     then Kind::Str
        when Type::Identifier then identifier(@program.value(n), locals)
        else                       Kind::None
        end
      when :literal then Kind::Bool
      when :paren   then kind(@program.arg(i, 1), locals)
      when :neg
        need(@program.arg(i, 1), Kind::Number, "-", locals)
        Kind::Number
      when :mul, :add
        need(@program.arg(i, 0), Kind::Number, op(i), locals)
        need(@program.arg(i, 2), Kind::Number, op(i), locals)
        Kind::Number
      when :cmp
        need(@program.arg(i, 0), Kind::Number, op(i), locals)
        need(@program.arg(i, 2), Kind::Number, op(i), locals)
        Kind::Bool
      when :eq
        a = value(@program.arg(i, 0), locals)
        b = value(@program.arg(i, 2), locals)
        problem("#{op(i)} compares #{describe(a)} with #{describe(b)}; in Crystal they are never equal", i) unless a == b || {a, b}.any? { |x| x.pending? || x.none? }
        Kind::Bool
      when :and, :or
        if @program.type(@program.arg(i, 1)) == Type::XorOperator
          need(@program.arg(i, 0), Kind::Number, "^", locals)
          need(@program.arg(i, 2), Kind::Number, "^", locals)
          Kind::Number
        else
          need(@program.arg(i, 0), Kind::Bool, op(i), locals)
          need(@program.arg(i, 2), Kind::Bool, op(i), locals)
          Kind::Bool
        end
      when :assign
        target = @program.arg(i, 0)
        assign(@program.lexeme(target), value(@program.arg(i, 2), locals), target, locals)
      when :opassign
        target = @program.arg(i, 0)
        need(@program.arg(i, 2), Kind::Number, op(i), locals)
        assign(@program.lexeme(target), Kind::Number, target, locals)
      when :call0
        builtin(@program.lexeme(i))
      when :call1, :call2, :command1, :command2
        kids = @program.children(i)
        name = @program.lexeme(kids[0])
        args(kids[1..]).each do |a|
          if name == "puts"
            value(a, locals)
          else
            need(a, Kind::Number, name, locals)
          end
        end
        builtin(name)
      when :call
        kids = @program.children(i)
        args(kids[2..]).each { |a| need(a, Kind::Number, "an input to #{@program.lexeme(kids[0])}", locals) }
        call(@program.lexeme(kids[0]))
      else
        Kind::None
      end
    end

    private def identifier(name : String, locals) : Kind
      locals[name]? || @globals[name]? || @constants[name]? || call(name)
    end

    private def call(name : String) : Kind
      @defs.has_key?(name) ? result(name) : Kind::Number # undefined names: Checker
    end

    private def builtin(name : String) : Kind
      NO_VALUE.includes?(name) ? Kind::None : Kind::Number
    end

    # A name's kind is set by its first assignment; later ones must agree.
    private def assign(name : String, k : Kind, at : Int32, locals) : Kind
      table = @globals.has_key?(name) ? @globals : locals
      if (was = table[name]?) && was != k && k != Kind::Pending && was != Kind::Pending
        problem("#{name} holds #{describe(was)}, so it can't be given #{describe(k)}", at)
      else
        table[name] ||= k
      end
      k
    end

    private def need(i : Int32, want : Kind, by : String, locals) : Nil
      k = value(i, locals)
      return if k == want || k == Kind::Pending || k == Kind::None
      problem("#{by} needs #{describe(want)}, not #{describe(k)}", i)
    end

    # ---- helpers -----------------------------------------------------------

    private def describe(k : Kind) : String
      case k
      when Kind::Number then "a number"
      when Kind::Bool   then "true or false"
      when Kind::Str    then "a string"
      else                   "no value"
      end
    end

    private def what(i : Int32) : String
      @program[i].level == 0 ? @program.value(@program[i]) : @program.lexeme(@program.children(i)[0])
    end

    private def op(i : Int32) : String
      @program.value(@program[@program.arg(i, 1)])
    end

    private def args(kids : Array(Int32)) : Array(Int32)
      kids.reject { |k| {Type::OpenParen, Type::CloseParen, Type::Comma}.includes?(@program.type(k)) }
    end

    private def ids(head : Int32) : Array(Int32)
      @program.children(head).select { |k| @program.type(k) == Type::Identifier }
    end

    private def body_of(block : Int32) : Array(Int32)
      @program.children(block).select { |k| @program.type(k) == Type::Statement }
    end

    private def problem(message : String, node : Int32) : Nil
      line, col = @program.location(node)
      @problems << Checker::Problem.new(message, line, col) unless @problems.any? { |p| p.line == line && p.col == col && p.message == message }
    end
  end
end
