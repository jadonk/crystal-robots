# What kind of value each expression gives, checked before a robot runs, so
# that robots mean what Crystal means (docs/PLAN.md, the true/false item).
#
# Crystal has true/false values of their own; robots store them as 1 and 0.
# That stays exact only if true/false and numbers never meet, so this refuses
# every place they would: a condition that isn't true/false (Crystal counts 0
# as true), && or || on numbers, == between different kinds, arithmetic or
# ordering on true/false, a name or function holding both. Strings are only
# for puts. It also refuses using what gives no value (puts, sleep, drive, a
# function ending in a loop or an if with no else), where robots use 0 and
# Crystal has nil.
#
# Function results are worked out together, repeating until none changes, so
# a function may call one written below it (as Crystal allows) and recursion
# settles from its base case; one that never settles is refused where its
# value is needed. Only then is everything checked, once. Function inputs
# hold numbers.
module CrystalRobots::Compiler
  class Kinds
    enum Kind
      Number
      Bool
      Str
      None    # no usable value
      Unknown # not settled yet, or already reported
    end

    # Builtins that give no value.
    NO_VALUE = {"puts", "sleep", "drive"}

    def self.check(program : Program, problems : Array(Checker::Problem)) : Nil
      new(program, problems).run
    end

    def initialize(@program : Program, @problems : Array(Checker::Problem))
      @defs = {} of String => Int32
      @results = {} of String => Kind
      @globals = {} of String => Kind
      @constants = {} of String => Kind
      @final = false
      @mixed = Set(String).new    # refused for mixing kinds
      @reported = Set(String).new # unsettled, already reported
    end

    def run : Nil
      top = @program.children(@program.root)
      top.each { |s| @defs[@program.lexeme(ids(@program.arg(s, 0))[0])] = s if @program[s].rule == :def }
      @defs.each_key { |name| @results[name] = Kind::Unknown }
      # results first, repeating until none changes (each pass can only
      # settle more of them, so this ends)
      (@defs.size + 2).times do
        before = @results.dup
        top_level(top)
        @defs.each_key { |name| @results[name] = function(name) }
        break if @results == before
      end
      # then everything once more, reporting
      @final = true
      top_level(top)
      @defs.each_key { |name| function(name) }
      top.each { |s| body(body_of(s), {} of String => Kind) if @program[s].rule == :main }
    end

    private def top_level(top : Array(Int32)) : Nil
      @globals.clear
      @constants.clear
      top.each do |s|
        case @program[s].rule
        when :def, :main
        when :global
          name = @program.lexeme(@program.children(s)[2])
          k = value(@program.children(s)[4], @constants)
          problem("#{name} is declared twice; declare each global once", s) if @globals.has_key?(name)
          @globals[name] ||= k
        else
          statement(s, @constants, [] of Kind) # a top-level assignment is a constant
        end
      end
    end

    # A function's result kind, from its returns and its last statement.
    private def function(name : String) : Kind
      d = @defs[name]
      locals = {} of String => Kind
      ids(@program.arg(d, 0))[1..].each { |p| locals[@program.lexeme(p)] = Kind::Number }
      returns = [] of Kind
      kinds = (returns + (body(body_of(d), locals, returns) || [] of Kind)).reject(&.unknown?).uniq
      return Kind::Unknown if kinds.empty?
      return Kind::None if kinds.includes?(Kind::None)
      return kinds[0] if kinds.size == 1
      problem("def #{name} gives #{kinds.map { |k| describe(k) }.join(" in one place and ")} in another; a function gives one kind of value", d)
      @mixed << name
      Kind::Unknown # reported here, not again where it's used
    end

    # ---- statements --------------------------------------------------------

    # The kinds a list of statements can leave as a function's result; nil
    # when every path has returned. Statements after a return never run, so
    # they are checked but give nothing.
    private def body(stmts : Array(Int32), locals, returns = [] of Kind) : Array(Kind)?
      last = [Kind::None].as(Array(Kind)?)
      stmts.each do |s|
        here = statement(s, locals, last ? returns : [] of Kind)
        last = here if last
      end
      last
    end

    private def statement(s : Int32, locals, returns : Array(Kind)) : Array(Kind)?
      case @program[s].rule
      when :exprstmt
        [kind(@program.arg(s, 0), locals)]
      when :return
        kids = @program.children(s)
        returns << (kids.size > 2 ? value(kids[1], locals) : Kind::None)
        nil
      when :if
        branches(s, locals, returns, nil)
      when :case
        branches(s, locals, returns, value(@program.arg(@program.arg(s, 0), 1), locals))
      when :while, :until
        condition(@program.arg(@program.arg(s, 0), 1), locals)
        body(body_of(s), locals, returns)
        [Kind::None]
      else
        [Kind::None]
      end
    end

    # An if (subject nil) or case: each arm's last statement; no else gives
    # no value.
    private def branches(s : Int32, locals, returns, subject : Kind?) : Array(Kind)?
      arms = [] of Array(Int32)
      has_else = false
      @program.children(s).each do |k|
        case @program.type(k)
        when Type::IfHead, Type::ElsifHead, Type::WhenHead
          test = @program.arg(k, 1)
          if subject
            w = value(test, locals)
            problem("this when compares #{describe(w)} with a case on #{describe(subject)}", test) unless w == subject || w.unknown? || subject.unknown?
          else
            condition(test, locals)
          end
          arms << [] of Int32
        when Type::ElseKeyword
          has_else = true
          arms << [] of Int32
        when Type::Statement
          arms.last << k unless arms.empty?
        end
      end
      results = arms.compact_map { |a| body(a, locals, returns) }
      results << [Kind::None] unless has_else
      results.empty? ? nil : results.flatten
    end

    private def condition(c : Int32, locals) : Nil
      k = value(c, locals)
      return if k.bool? || k.unknown?
      problem(k.number? ? "a condition must be true or false; compare the number (for example x != 0), since Crystal counts 0 as true" : "a condition must be true or false, not #{describe(k)}", c)
    end

    # ---- expressions -------------------------------------------------------

    # An expression whose value is used. What gives no value, strings
    # outside puts, and an unsettled function are refused here, once.
    private def value(i : Int32, locals, strings = false) : Kind
      k = kind(i, locals)
      if k.none?
        problem("#{what(i)} gives no value, so it can't be used as one here", inner(i))
        return Kind::Unknown
      end
      if k.str? && !strings
        problem("a string can only be printed with puts", inner(i))
        return Kind::Unknown
      end
      if k.unknown? && @final && (name = called(i)) && !@mixed.includes?(name) && @results[name].unknown? && @reported.add?(name)
        problem("def #{name} never settles on a value: every path leads back to calling itself", @defs[name])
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
      when :neg     then need(@program.arg(i, 1), Kind::Number, "-", locals) ? Kind::Number : Kind::Unknown
      when :mul, :add
        both(i, Kind::Number, op(i), locals) ? Kind::Number : Kind::Unknown
      when :cmp
        both(i, Kind::Number, op(i), locals) ? Kind::Bool : Kind::Unknown
      when :eq
        a = value(@program.arg(i, 0), locals)
        b = value(@program.arg(i, 2), locals)
        return Kind::Unknown if a.unknown? || b.unknown?
        problem("#{op(i)} compares #{describe(a)} with #{describe(b)}; in Crystal they are never equal", i) unless a == b
        Kind::Bool
      when :and, :or
        if @program.type(@program.arg(i, 1)) == Type::XorOperator
          both(i, Kind::Number, "^", locals) ? Kind::Number : Kind::Unknown
        else
          both(i, Kind::Bool, op(i), locals) ? Kind::Bool : Kind::Unknown
        end
      when :assign
        target = @program.arg(i, 0)
        assign(@program.lexeme(target), value(@program.arg(i, 2), locals), target, locals)
      when :opassign
        target = @program.arg(i, 0)
        need(@program.arg(i, 2), Kind::Number, op(i), locals)
        was = identifier(@program.lexeme(target), locals)
        unless was.number? || was.unknown?
          problem("#{op(i)} needs a number, not #{describe(was)}", target)
          return Kind::Unknown
        end
        assign(@program.lexeme(target), Kind::Number, target, locals)
      when :call0
        builtin(@program.lexeme(i))
      when :call1, :call2, :command1, :command2
        kids = @program.children(i)
        name = @program.lexeme(kids[0])
        args(kids[1..]).each { |a| name == "puts" ? value(a, locals, strings: true) : need(a, Kind::Number, name, locals) }
        builtin(name)
      when :call
        kids = @program.children(i)
        name = @program.lexeme(kids[0])
        args(kids[2..]).each { |a| need(a, Kind::Number, "an input to #{name}", locals) }
        @results[name]? || Kind::Unknown
      else
        Kind::None
      end
    end

    # Unknown, never a guess, for what isn't set yet (a constant used above
    # its line: the robot stops there when it runs).
    private def identifier(name : String, locals) : Kind
      locals[name]? || @globals[name]? || @constants[name]? || @results[name]? || Kind::Unknown
    end

    private def builtin(name : String) : Kind
      NO_VALUE.includes?(name) ? Kind::None : Kind::Number
    end

    # A name's kind is set by its first assignment; later ones must agree.
    private def assign(name : String, k : Kind, at : Int32, locals) : Kind
      table = @globals.has_key?(name) ? @globals : locals
      was = table[name]?
      if was && !was.unknown? && !k.unknown? && was != k
        problem("#{name} holds #{describe(was)}, so it can't be given #{describe(k)}", at)
      elsif !was || was.unknown?
        table[name] = k
      end
      k
    end

    # Both operands of i must be `want`; false when either can't be known.
    private def both(i : Int32, want : Kind, by : String, locals) : Bool
      a = need(@program.arg(i, 0), want, by, locals)
      b = need(@program.arg(i, 2), want, by, locals)
      a && b
    end

    private def need(i : Int32, want : Kind, by : String, locals) : Bool
      k = value(i, locals)
      return false if k.unknown?
      problem("#{by} needs #{describe(want)}, not #{describe(k)}", inner(i)) unless k == want
      k == want
    end

    # ---- helpers -----------------------------------------------------------

    # The function a call or bare name calls, if any.
    private def called(i : Int32) : String?
      i = inner(i)
      case @program[i].rule
      when :call then @program.lexeme(@program.children(i)[0])
      when :lex  then (name = @program.value(@program[i])) && @defs.has_key?(name) ? name : nil
      end
    end

    # Through parentheses, to what they hold.
    private def inner(i : Int32) : Int32
      @program[i].rule == :paren ? inner(@program.arg(i, 1)) : i
    end

    private def describe(k : Kind) : String
      case k
      when .number? then "a number"
      when .bool?   then "true or false"
      when .str?    then "a string"
      else               "no value"
      end
    end

    private def what(i : Int32) : String
      i = inner(i)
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

    # Problems only in the final pass; each once.
    private def problem(message : String, node : Int32) : Nil
      return unless @final
      line, col = @program.location(node)
      @problems << Checker::Problem.new(message, line, col) unless @problems.any? { |p| p.line == line && p.col == col && p.message == message }
    end
  end
end
