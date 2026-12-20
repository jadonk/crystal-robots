require "./field"

# A second execution path for `Robot`, alongside the fiber-based
# `start`/`cycle`/`stop` in `field.cr`: `start_stepwise`/`step!` run the
# same program, against the same `RobotHost`, at the same per-cycle
# granularity, but without `spawn`/`Channel`/`Fiber`, without ever
# calling `raise` once a match is under way, and without allocating as a
# match runs.
#
# All three restrictions come from `wasm32-unknown-wasi`, which is the
# reason this file exists (`src/browser.cr`'s `crd_battle`, and the CGI's
# `run_match` there): Crystal 1.18.2 has no working exception handling on
# that target -- `raise` always traps the module, even a `raise`
# immediately rescued in the same function -- so a robot's runtime error
# cannot be signalled by raising and rescuing the way `field.cr`'s
# `Interpreter::RuntimeError` is. Fibers, which `field.cr` uses to
# interleave robots one instruction at a time, are not trusted there
# either. And its allocator never frees: anything allocated during a
# request stays until the request ends, and the WASM host API caps a
# request at 128 MiB, so a match must not allocate per cycle.
#
# The technique: an explicit machine instead of recursion. `@tasks` is a
# stack of `Task` structs (what to do next) and `@vals` a stack of values
# (results waiting for their consumer); both are reused, as are call
# frames (`@@frame_pool`, shared by every robot, since matches run one at
# a time) and every per-node lookup (`kids`, `text`, ...),
# so after warming up a match allocates nothing but what a robot itself
# produces (its `puts` lines, its error notes). Each task does what one
# step of `Interpreter`'s recursion does, in the same order. A `Charge`
# task is `Interpreter#tick`: it charges one cycle and returns from the
# machine, which is the pause; the next `step!` carries on from the task
# below it. `break` and `return` unwind `@tasks` to their loop or call
# marker, as `BreakSignal` and `ReturnSignal` unwind `Interpreter`'s
# stack. spec/step_parity_spec.cr holds the two paths to the same match.
#
# Each restart starts afresh, as `field.cr`'s fiber path does with a new
# `Interpreter`: top-level code runs again and globals, constants and
# `def`s are rebuilt. Where native code raises on a robot's program (a
# literal outside Int32, `tan` overflowing, `break` or `return` with
# nothing to leave), the fiber path takes the robot out with the
# exception's class and message; `fatal` does the same here.
module CrystalRobots::Battle
  alias Value = CrystalRobots::Compiler::Value
  alias Type = CrystalRobots::Compiler::Type

  private record StepFunction, name : String, params : Array(String), body : Int32

  # What the machine does next. `node` is a program node; `a` and `b` are
  # small operands whose meaning depends on `op` (see `Robot#run_machine`).
  private enum Op
    Charge     # a: cycles still to charge
    TopSeq     # a: index into the root's children
    TopConst   # node: the assignment statement; value on @vals
    TopStore   # node: the assignment statement; value on @vals
    TopGlobal  # node: the global statement; value on @vals
    TopPop     # drop the statement's result, pop the constants frame
    Exec       # node: a statement; pushes its result (or nil)
    ExprDone   # charge `statement`, keep the result
    Return     # value on @vals
    FinishCall # unwind to the call marker with the value on @vals
    Break      # unwind to the loop marker
    IfSeq      # node: if statement; a: child index; b: taken
    IfCond     # node, a: as IfSeq; condition value on @vals
    IfStmt     # node, a: as IfSeq; statement result on @vals
    CaseStart  # node: case statement; subject on @vals
    CaseSeq    # node; a: child index; b: 1 once a branch matched
    CaseWhen   # node, a, b: as CaseSeq; when-value on @vals
    CaseStmt   # node, a, b: as CaseSeq; statement result on @vals
    LoopExit   # marker; node: loop statement; a: @vals depth
    LoopCheck  # node: loop statement; a: 1 for while, 0 for until
    LoopTest   # node, a: as LoopCheck; condition value on @vals
    LoopBranch # node, a: as LoopCheck; b: 1 to run the body
    Drop       # drop one value
    Body       # node: the block; a: statement index; last value on @vals
    BodyNext   # node, a: as Body; statement result on @vals
    CallMark   # marker; a: @vals depth
    MainMark   # marker; a: @vals depth
    GlobalSet  # node: global statement; value on @vals
    Eval       # node: an expression; pushes its value
    PushInt    # a: the value
    Neg        # operand on @vals
    Binop      # node: the operator expression; operands on @vals
    ShortRight # node: && or ||; left on @vals: push 0 in place of the right, or evaluate it
    Assign     # node: the assignment; value on @vals
    DoAssign   # node: the assignment; value on @vals
    OpAssign   # node: the assignment; left and right on @vals
    Number     # node: a number literal
    PushString # node: a string literal
    Lookup     # node: an identifier
    Builtin    # node: the name node; a: argument count on @vals
    CallUser   # node: the name node; a: argument count on @vals
  end

  private record Task, op : Op, node : Int32 = 0, a : Int32 = 0, b : Int32 = 0

  class Robot
    alias ExternalStep = Proc(Tuple(Symbol, String?))
    @external_step : ExternalStep? = nil
    @host : RobotHost? = nil
    @main_node = -1
    @globals = {} of String => Value
    @constants = {} of String => Value
    @functions = {} of String => StepFunction
    @frames = [] of Hash(String, Value)
    # Call frames not in use, shared by all robots: each match's robots are
    # new, and a pool of their own would allocate its frames afresh every
    # fight. A robot gives its frames back when its match ends.
    @@frame_pool = [] of Hash(String, Value)
    # The machine's stacks, taken from shared pools when a match starts and
    # given back when it ends (`finish_stepwise`), like the frames: a new
    # robot's own stacks would grow again in every fight.
    @tasks = [] of Task
    @vals = [] of Value?
    @args = [] of Value
    @@task_pool = [] of Array(Task)
    @@val_pool = [] of Array(Value?)
    @@arg_pool = [] of Array(Value)
    # The source as it was when the match started, for `program`.
    @step_source : String? = nil
    @halted = false
    @code : StepCode? = nil
    @attempt_done : Symbol? = nil
    @attempt_error : String? = nil
    property step_costs : Compiler::Interpreter::Costs = Compiler::Interpreter::Costs.crobots

    # Install a runner whose call advances exactly one charged cycle unit.
    # Results are {:paused, nil}, {:completed, nil}, {:error, message}, or
    # {:fatal, message} (the robot out at once, as `fatal`).
    def external_step=(step : ExternalStep) : Nil
      @external_step = step
    end

    # Parse and check the program, same gate as `start`; does not spawn
    # anything and never raises: `Parser.try_parse` reports a bad source
    # as a return value. `step!` is a no-op until this succeeds.
    def start_stepwise : Nil
      @step_source = @source
      code = StepCode.for(@source)
      if (error = code.error)
        @error = error
        @active = false
        return
      end
      @code = code
      @tasks = @@task_pool.pop? || [] of Task
      @vals = @@val_pool.pop? || [] of Value?
      @args = @@arg_pool.pop? || [] of Value
      @active = true
      @host = RobotHost.new(self, @field)
    end

    # Advance this robot by exactly one charged cycle-unit: carry on from
    # the last pause, or start the next attempt at running the program.
    # When that unit was the last of an attempt -- `main` returned or fell
    # through, or a runtime error fired -- restarts (CROBOTS restarts
    # `main` on return or failure) unless repeated errors mark the robot
    # failed, mirroring `field.cr`'s fiber path.
    def step! : Nil
      return unless @active
      @attempt_done = nil
      @attempt_error = nil
      @halted = false
      if (external = @external_step)
        status, message = external.call
        @cycles += 1 if status == :paused
        @attempt_done = status unless status == :paused
        @attempt_error = message if status == :error || status == :fatal
      else
        start_attempt if @tasks.empty?
        run_machine
      end
      case @attempt_done
      when :fatal
        @error = @attempt_error
        @active = false
      when :error
        message = @attempt_error || "runtime error"
        note("runtime error: #{message}")
        if (@errors += 1) >= MAX_ERRORS
          @error = "runtime error: #{message}"
          @active = false
        else
          @restarts += 1
          @cycles += 1
        end
      when :completed
        @restarts += 1
        @cycles += 1
      else
        # paused mid-attempt; nothing else to do this round
      end
    end

    # Each attempt starts afresh, as the fiber path's new `Interpreter`
    # does on every restart: top-level code runs again (its `puts`, its
    # `rand` and its actuator calls included), and globals, constants and
    # functions are rebuilt -- by clearing, so no new storage.
    private def start_attempt : Nil
      return if @code.nil?
      @globals.clear
      @constants.clear
      @functions.clear
      @frames.each { |frame| release_frame(frame) }
      @frames.clear
      @tasks.clear
      @vals.clear
      @main_node = -1
      @tasks << Task.new(Op::TopSeq, 0, 0)
    end

    private def halt(done : Symbol, message : String? = nil) : Nil
      return if @halted
      @halted = true
      @attempt_done = done
      @attempt_error = message
      @tasks.clear
      @vals.clear
    end

    private def runtime_error(message : String) : Nil
      halt(:error, message)
    end

    # What the fiber path's `fail` does for an exception other than a
    # runtime error: the robot is out at once, with the exception's class
    # and message. Signalled, not raised, like `runtime_error`.
    private def fatal(message : String) : Nil
      halt(:fatal, message)
    end

    # ---- the machine ----

    private def push(op : Op, node : Int32 = 0, a : Int32 = 0, b : Int32 = 0) : Nil
      @tasks << Task.new(op, node, a, b)
    end

    # `Interpreter#tick` before the task underneath: push that task first.
    private def charge(n : Int32) : Nil
      push(Op::Charge, 0, n)
    end

    private def pop_val : Value?
      @vals.pop
    end

    private def pop_value : Value
      @vals.pop || 0
    end

    # Runs tasks until a `Charge` pauses, or the attempt ends.
    private def run_machine : Nil
      program = @code.try(&.program)
      return if program.nil?
      until @halted
        task = @tasks.pop? || break
        node = task.node
        case task.op
        in .charge?
          next if task.a <= 0
          @cycles += 1
          charge(task.a - 1)
          return
        in .top_seq?
          top_seq(program, task.a)
        in .top_const?
          push(Op::TopStore, node)
          charge(@step_costs.store)
        in .top_store?
          name = text(kids(kids(node)[0])[0])
          @constants[name] = pop_value
          charge(@step_costs.statement)
        in .top_global?
          @globals[text(kids(node)[2])] = pop_value
        in .top_pop?
          pop_val
          @frames.pop?
        in .exec?
          exec(program, node)
        in .expr_done?
          charge(@step_costs.statement)
        in .return?
          push(Op::FinishCall)
          charge(@step_costs.branch)
        in .finish_call?
          finish_call(pop_value)
        in .break?
          do_break
        in .if_seq?
          if_seq(program, node, task.a, task.b == 1)
        in .if_cond?
          taken = truthy?(pop_value)
          push(Op::IfSeq, node, task.a + 1, taken ? 1 : 0)
          charge(@step_costs.branch)
        in .if_stmt?
          value = pop_val
          pop_val
          @vals << value
          push(Op::IfSeq, node, task.a + 1, 1)
        in .case_start?
          @vals << nil # the result, above the subject
          push(Op::CaseSeq, node, 1, 0)
        in .case_seq?
          case_seq(program, node, task.a, task.b)
        in .case_when?
          when_value = pop_value
          subject = @vals[-2]
          push(Op::CaseSeq, node, task.a + 1, when_value == subject ? 1 : 0)
          charge(@step_costs.branch)
        in .case_stmt?
          value = pop_val
          pop_val
          @vals << value
          push(Op::CaseSeq, node, task.a + 1, task.b)
        in .loop_exit?
          # reached when the loop's test fails; the loop's result is nil
          @vals << nil
        in .loop_check?
          push(Op::LoopTest, node, task.a)
          push(Op::Eval, kids(kids(node)[0])[1])
        in .loop_test?
          test = truthy?(pop_value) == (task.a == 1)
          push(Op::LoopBranch, node, task.a, test ? 1 : 0)
          charge(@step_costs.branch)
        in .loop_branch?
          if task.b == 1
            push(Op::LoopCheck, node, task.a)
            push(Op::Drop)
            @vals << 0
            push(Op::Body, node, 0)
          end
        in .drop?
          pop_val
        in .body?
          body = body_of(node)
          if task.a < body.size
            push(Op::BodyNext, node, task.a)
            push(Op::Exec, body[task.a])
          end
        in .body_next?
          value = pop_val
          pop_val
          @vals << (value || 0)
          push(Op::Body, node, task.a + 1)
        in .call_mark?, .main_mark?
          # markers are only ever unwound to, never run
        in .global_set?
          @globals[text(kids(node)[2])] = pop_value
          @vals << nil
        in .eval?
          eval(program, node)
        in .push_int?
          @vals << task.a
        in .neg?
          if (iv = int(pop_value))
            push(Op::PushInt, 0, 0 &- iv)
            charge(@step_costs.operator)
          end
        in .short_right?
          left = @vals.last.not_nil!
          op = program.type(kids(node)[1])
          if binop(op, left, 0) == binop(op, left, 1)
            @vals << 0
          else
            push(Op::Eval, kids(node)[2])
          end
        in .binop?
          right = pop_value
          left = pop_value
          if (value = binop(program.type(kids(node)[1]), left, right))
            @vals << value
            charge(@step_costs.operator)
          end
        in .assign?
          @vals << pop_value
          push(Op::DoAssign, node)
          charge(@step_costs.store)
        in .do_assign?
          @vals << assign(text(kids(node)[0]), pop_value)
        in .op_assign?
          right = pop_value
          left = pop_value
          if (value = binop(opassign_op(program, node), left, right))
            @vals << value
            push(Op::DoAssign, node)
            charge(@step_costs.fetch + @step_costs.operator + @step_costs.store)
          end
        in .number?
          number_text = text(node)
          if (number = number_text.to_i32?)
            @vals << number
          else
            fatal("ArgumentError: Invalid Int32: #{number_text.inspect}")
          end
        in .push_string?
          @vals << string_literal(node)
        in .lookup?
          @vals << lookup(text(node))
        in .builtin?
          take_args(task.a)
          if (value = builtin(text(node), @args))
            @vals << value
          end
        in .call_user?
          take_args(task.a)
          call_user(text(node), @args)
        end
      end
    end

    # Pops `count` values into `@args`, first argument first.
    private def take_args(count : Int32) : Nil
      @args.clear
      start = @vals.size - count
      count.times { |k| @args << (@vals[start + k] || 0) }
      truncate_vals(start)
    end

    # Drops values down to `depth`, without `Array#pop(n)`'s new array.
    private def truncate_vals(depth : Int32) : Nil
      while @vals.size > depth
        @vals.pop
      end
    end

    # ---- top level, run again on every attempt, in source order ----
    # As `Interpreter#run`: a `def` is defined when it is reached, a
    # `global` and other statements run in order, the last `main` is the
    # one that runs, after everything else.
    private def top_seq(program : Compiler::Program, index : Int32) : Nil
      root = kids(program.root)
      if index >= root.size
        run_main
        return
      end
      stmt = root[index]
      push(Op::TopSeq, 0, index + 1)
      case program[stmt].rule
      when :def
        define_function(stmt)
      when :main
        @main_node = stmt
      when :global
        push(Op::TopGlobal, stmt)
        push(Op::Eval, kids(stmt)[4])
      else
        expr = kids(stmt)[0]
        if program[stmt].rule == :exprstmt && program[expr].rule == :assign
          push(Op::TopConst, stmt)
          push(Op::Eval, kids(expr)[2])
        else
          @frames << @constants
          push(Op::TopPop)
          push(Op::Exec, stmt)
        end
      end
    end

    private def define_function(stmt : Int32) : Nil
      fn = code.function(stmt)
      @functions[fn.name] = fn if fn
    end

    # ---- calls ----

    private def run_main : Nil
      @frames << take_frame
      push(Op::MainMark, 0, @vals.size)
      push(Op::FinishCall)
      @vals << 0
      push(Op::Body, @main_node, 0) if @main_node >= 0
    end

    private def call_user(name : String, args : Array(Value)) : Nil
      fn = @functions[name]?
      if fn.nil?
        runtime_error("undefined function #{name}")
        return
      end
      if @frames.size > Compiler::Interpreter::MAX_CALL_DEPTH
        runtime_error("call depth exceeded #{Compiler::Interpreter::MAX_CALL_DEPTH} in #{name}")
        return
      end
      if fn.params.size != args.size
        runtime_error("#{name} expects #{fn.params.size} arguments, got #{args.size}")
        return
      end
      frame = take_frame
      fn.params.each_with_index { |param, k| frame[param] = args[k] }
      @frames << frame
      push(Op::CallMark, 0, @vals.size)
      push(Op::FinishCall)
      @vals << 0
      push(Op::Body, fn.body, 0)
    end

    # A `return`, or a body falling off its end: unwind to the innermost
    # call (open loops inside it are abandoned, as `ReturnSignal` passes
    # through `exec_loop`), pop its frame, and hand the value on.
    private def finish_call(value : Value) : Nil
      while (task = @tasks.pop?)
        case task.op
        when .call_mark?
          truncate_vals(task.a)
          release_frame(@frames.pop)
          @vals << value
          return
        when .main_mark?
          release_frame(@frames.pop)
          halt(:completed)
          return
        end
      end
      fatal("CrystalRobots::Compiler::Interpreter::ReturnSignal: return")
    end

    # `break`: unwind to the innermost loop, even across calls (their
    # frames go), as `BreakSignal` passes through `Interpreter#call`. With
    # no loop before `main`'s end, the signal leaves the program.
    private def do_break : Nil
      while (task = @tasks.pop?)
        case task.op
        when .loop_exit?
          truncate_vals(task.a)
          @vals << nil
          return
        when .call_mark?
          release_frame(@frames.pop)
        when .main_mark?
          break
        end
      end
      fatal("CrystalRobots::Compiler::Interpreter::BreakSignal: break")
    end

    # At the end of a match: frames back to the shared pool.
    def finish_stepwise : Nil
      @frames.each { |frame| release_frame(frame) }
      @frames.clear
      return if @code.nil? # never took pooled stacks
      @@task_pool << @tasks.clear
      @@val_pool << @vals.clear
      @@arg_pool << @args.clear
      @tasks = [] of Task
      @vals = [] of Value?
      @args = [] of Value
    end

    # The robot's program as its own tree, parsed afresh from the source
    # its match started with (nil if that does not parse): step robots
    # share one through `StepCode`, which must stay unchanged for other
    # matches.
    def program : Compiler::Program?
      source = @step_source
      return @program if source.nil?
      program = Compiler::Program.new(source)
      Compiler::Parser.try_parse(program) ? nil : program
    end

    private def take_frame : Hash(String, Value)
      @@frame_pool.pop? || {} of String => Value
    end

    private def release_frame(frame : Hash(String, Value)?) : Nil
      return if frame.nil? || frame.same?(@constants) || frame.same?(@globals)
      frame.clear
      @@frame_pool << frame
    end

    # ---- statements ----

    private def exec(program : Compiler::Program, stmt : Int32) : Nil
      case program[stmt].rule
      when :exprstmt
        push(Op::ExprDone)
        push(Op::Eval, kids(stmt)[0])
      when :return
        k = kids(stmt)
        push(Op::Return)
        if k.size > 2
          push(Op::Eval, k[1])
        else
          @vals << 0
        end
      when :break
        push(Op::Break)
        charge(@step_costs.branch)
      when :if
        @vals << nil
        push(Op::IfSeq, stmt, 0, 0)
      when :while, :until
        push(Op::LoopExit, stmt, @vals.size)
        push(Op::LoopCheck, stmt, program[stmt].rule == :while ? 1 : 0)
      when :case
        push(Op::CaseStart, stmt)
        push(Op::Eval, kids(kids(stmt)[0])[1])
      when :global
        push(Op::GlobalSet, stmt)
        push(Op::Eval, kids(stmt)[4])
      when :def
        define_function(stmt)
        @vals << nil
      else
        runtime_error("cannot execute #{program[stmt].rule}")
      end
    end

    # The result so far sits on @vals; the scan stops at the first head
    # after a taken branch, as `Interpreter#exec_if`'s `break if taken`.
    private def if_seq(program : Compiler::Program, stmt : Int32, index : Int32, taken : Bool) : Nil
      k = kids(stmt)
      return if index >= k.size
      child = k[index]
      case program.type(child)
      when Type::IfHead, Type::ElsifHead
        return if taken
        push(Op::IfCond, stmt, index)
        push(Op::Eval, kids(child)[1])
      when Type::ElseKeyword
        return if taken
        push(Op::IfSeq, stmt, index + 1, 1)
      when Type::Statement
        if taken
          push(Op::IfStmt, stmt, index)
          push(Op::Exec, child)
        else
          push(Op::IfSeq, stmt, index + 1, 0)
        end
      else
        push(Op::IfSeq, stmt, index + 1, taken ? 1 : 0)
      end
    end

    # @vals holds the subject, then the result so far. `matched` is 1 once a
    # `when` or the `else` matched: `Interpreter#exec_case`'s `taken` and
    # `done`, which a `when` only tests before a match, so they always
    # agree here. At the end the result replaces the subject.
    private def case_seq(program : Compiler::Program, stmt : Int32, index : Int32, matched : Int32) : Nil
      k = kids(stmt)
      done = matched == 1
      if index >= k.size
        finish_case
        return
      end
      child = k[index]
      case program.type(child)
      when Type::WhenHead
        if done
          finish_case
          return
        end
        push(Op::CaseWhen, stmt, index, matched)
        push(Op::Eval, kids(child)[1])
      when Type::ElseKeyword
        if done
          finish_case
          return
        end
        push(Op::CaseSeq, stmt, index + 1, 1)
      when Type::Statement
        if done
          push(Op::CaseStmt, stmt, index, matched)
          push(Op::Exec, child)
        else
          push(Op::CaseSeq, stmt, index + 1, matched)
        end
      else
        push(Op::CaseSeq, stmt, index + 1, matched)
      end
    end

    private def finish_case : Nil
      result = pop_val
      pop_val
      @vals << result
    end

    # ---- expressions ----

    private def eval(program : Compiler::Program, i : Int32) : Nil
      case program[i].rule
      when :lex
        eval_leaf(program, i)
      when :literal
        push(Op::PushInt, 0, program.type(kids(i)[0]) == Type::TrueKeyword ? 1 : 0)
        charge(@step_costs.fetch)
      when :paren
        push(Op::Eval, kids(i)[1])
      when :neg
        push(Op::Neg)
        push(Op::Eval, kids(i)[1])
      when :and, :or, :mul, :add, :cmp, :eq
        # && and || as Crystal: the right side runs only when the left doesn't
        # decide. (^ shares the :or rule with ||, but evaluates both sides.)
        k = kids(i)
        push(Op::Binop, i)
        if {:and, :or}.includes?(program.node(i).rule) && program.type(k[1]) != Type::XorOperator
          push(Op::ShortRight, i)
        else
          push(Op::Eval, k[2])
        end
        push(Op::Eval, k[0])
      when :assign
        push(Op::Assign, i)
        push(Op::Eval, kids(i)[2])
      when :opassign
        # The left operand is read before the right one is evaluated, and
        # must exist, as in `Interpreter#eval`.
        name = text(kids(i)[0])
        unless defined_var?(name)
          runtime_error("undefined variable #{name}")
          return
        end
        @vals << lookup(name)
        push(Op::OpAssign, i)
        push(Op::Eval, kids(i)[2])
      when :call0
        push(Op::Builtin, i, 0)
        charge(@step_costs.builtin)
      when :call1, :command1, :call2, :command2
        args = call_args(i, 1)
        push(Op::Builtin, kids(i)[0], args.size)
        charge(@step_costs.builtin)
        args.reverse_each { |arg| push(Op::Eval, arg) }
      when :call
        args = call_args(i, 2)
        push(Op::CallUser, kids(i)[0], args.size)
        charge(@step_costs.call)
        args.reverse_each { |arg| push(Op::Eval, arg) }
      else
        runtime_error("cannot evaluate #{program[i].rule}")
      end
    end

    private def eval_leaf(program : Compiler::Program, i : Int32) : Nil
      case program.type(i)
      when Type::Number
        push(Op::Number, i)
        charge(@step_costs.fetch)
      when Type::String
        push(Op::PushString, i)
        charge(@step_costs.fetch)
      when Type::Identifier
        name = text(i)
        if defined_var?(name)
          push(Op::Lookup, i)
          charge(@step_costs.fetch)
        elsif @functions.has_key?(name)
          push(Op::CallUser, i, 0)
          charge(@step_costs.call)
        else
          runtime_error("undefined variable or function #{name}")
        end
      when Type::ZeroArgMethod
        push(Op::Builtin, i, 0)
        charge(@step_costs.builtin)
      else
        runtime_error("#{program.type(i)} is not a value")
      end
    end

    private def opassign_op(program : Compiler::Program, i : Int32) : Type
      case program.type(kids(i)[1])
      when Type::AddAssign then Type::AddOperator
      when Type::SubAssign then Type::SubOperator
      when Type::MulAssign then Type::MulOperator
      else                      Type::ModOperator
      end
    end

    private def defined_var?(name : String) : Bool
      (@frames.last?.try(&.has_key?(name)) || false) || @globals.has_key?(name) || @constants.has_key?(name)
    end

    private def lookup(name : String) : Value
      if (frame = @frames.last?) && frame.has_key?(name)
        frame[name]
      elsif @globals.has_key?(name)
        @globals[name]
      elsif @constants.has_key?(name)
        @constants[name]
      else
        0
      end
    end

    private def assign(name : String, value : Value) : Value
      if @globals.has_key?(name)
        @globals[name] = value
      elsif (frame = @frames.last?)
        frame[name] = value
      else
        @constants[name] = value
      end
      value
    end

    private def truthy?(v : Value) : Bool
      v.is_a?(String) || v != 0
    end

    private def int(v : Value) : Int32?
      return v if v.is_a?(Int32)
      runtime_error("expected a number, got #{v.inspect}")
      nil
    end

    private def binop(op : Type, l : Value, r : Value) : Value?
      a = int(l)
      return nil if a.nil?
      b = int(r)
      return nil if b.nil?
      case op
      when Type::AddOperator then a &+ b
      when Type::SubOperator then a &- b
      when Type::MulOperator then a &* b
      when Type::FloorDivOperator, Type::DivOperator
        # As Crystal: dividing by zero stops the robot.
        return runtime_error(CrystalRobots::Compiler::Interpreter::DIVISION_BY_ZERO) if b == 0
        b == -1 ? 0 &- a : a // b
      when Type::ModOperator
        return runtime_error(CrystalRobots::Compiler::Interpreter::DIVISION_BY_ZERO) if b == 0
        b == -1 ? 0 : a % b
      when Type::EqOperator  then a == b ? 1 : 0
      when Type::NeOperator  then a != b ? 1 : 0
      when Type::LtOperator  then a < b ? 1 : 0
      when Type::GtOperator  then a > b ? 1 : 0
      when Type::LeOperator  then a <= b ? 1 : 0
      when Type::GeOperator  then a >= b ? 1 : 0
      when Type::AndOperator then a != 0 && b != 0 ? 1 : 0
      when Type::OrOperator  then a != 0 || b != 0 ? 1 : 0
      when Type::XorOperator then a ^ b
      else
        runtime_error("unknown operator #{op}")
        nil
      end
    end

    # A builtin's result, or nil after a runtime error or fatal.
    private def builtin(name : String, args : Array(Value)) : Value?
      host = @host
      if host.nil?
        runtime_error("no host")
        return nil
      end
      case name
      when "puts"
        host.puts(args[0])
        0
      when "damage" then host.damage
      when "speed"  then host.speed
      when "loc_x"  then host.loc_x
      when "loc_y"  then host.loc_y
      when "sleep"  then host.sleep
      when "rand"   then (a = int(args[0])) ? host.rand(a) : nil
      when "sqrt"   then (a = int(args[0])) ? host.sqrt(a) : nil
      when "sin"    then (a = int(args[0])) ? host.sin(a) : nil
      when "cos"    then (a = int(args[0])) ? host.cos(a) : nil
      when "tan"
        return nil unless (a = int(args[0]))
        host.tan?(a) || begin
          fatal("OverflowError: Arithmetic overflow") # native `tan` raises this
          nil
        end
      when "atan" then (a = int(args[0])) ? host.atan(a) : nil
      when "scan"
        (a = int(args[0])) && (b = int(args[1])) ? host.scan(a, b) : nil
      when "cannon"
        (a = int(args[0])) && (b = int(args[1])) ? host.cannon(a, b) : nil
      when "drive"
        (a = int(args[0])) && (b = int(args[1])) ? host.drive(a, b) : nil
      else
        runtime_error("unknown builtin #{name}")
        nil
      end
    end

    # ---- per-program caches, shared through `StepCode` ----

    private def code : StepCode
      @code.not_nil!
    end

    private def kids(i : Int32) : Array(Int32)
      code.kids(i)
    end

    private def text(i : Int32) : String
      code.text(i)
    end

    private def string_literal(i : Int32) : String
      code.string_literal(i)
    end

    private def body_of(block : Int32) : Array(Int32)
      code.body_of(block)
    end

    private def call_args(i : Int32, from : Int32) : Array(Int32)
      code.call_args(i, from)
    end
  end

  # Why a robot's source can't run (its parse error or checker problems),
  # or nil. Goes through `StepCode`, so a caller that checks entrants
  # before their matches (the browser's tournament) parses each source
  # once, not once to check and again to fight.
  def self.source_error(source : String) : String?
    StepCode.for(source).error
  end

  # Whether the browser can compile the source to a resumable WebAssembly
  # robot, and the name of its `index`th `def` (for its call-depth error),
  # both through `StepCode`'s parse.
  def self.compilable?(source : String) : Bool
    StepCode.for(source).compilable?
  end

  # The source's `index`th identifier name (`Program#identifier_names`),
  # for a compiled robot's undefined-name error.
  def self.identifier_name(source : String, index : Int32) : String?
    StepCode.for(source).program.identifier_names[index]?
  end

  # The number of parameters of the source's function `name`.
  def self.function_arity(source : String, name : String) : Int32
    StepCode.for(source).function_arity(name)
  end

  def self.function_name(source : String, index : Int32) : String?
    StepCode.for(source).function_names[index]?
  end

  # A compiled robot's error code (`error_code`, src/compiler/wasm_resumable.cr)
  # as the interpreter's message. The browser and the specs both use this.
  def self.compiled_error(source : String, code : Int32) : String
    if code == Compiler::WASM_Emitter::DIVISION_BY_ZERO_CODE
      Compiler::Interpreter::DIVISION_BY_ZERO
    elsif code > 0
      "call depth exceeded #{Compiler::Interpreter::MAX_CALL_DEPTH} in #{function_name(source, code - 1) || "unknown"}"
    else
      id, kind = (-code - 1).divmod(3)
      name = identifier_name(source, id) || "unknown"
      case kind
      when 0 then "undefined variable or function #{name}"
      when 1 then "undefined variable #{name}"
      else        "#{name} expects #{function_arity(source, name)} arguments, got 0"
      end
    end
  end

  # A robot's source, parsed and checked once and shared by every match
  # that runs it in this process, with each node's children, text, body
  # and call arguments computed once. Parsing allocates heavily (several
  # MiB for a large robot), and on wasm32 nothing is freed, so a
  # tournament that parsed every robot again for every fight ran out of
  # memory. Read-only once built, except for the lazy caches; private to
  # this module, and robots keep it out of `Robot#program`, so nothing
  # else can change what other matches share.
  private class StepCode
    CACHE_MAX = 64
    @@cache = {} of String => StepCode

    def self.for(source : String) : StepCode
      if (code = @@cache[source]?)
        return code
      end
      @@cache.clear if @@cache.size >= CACHE_MAX
      @@cache[source] = new(source)
    end

    getter program : Compiler::Program
    # The parse error or the checker's problems, as `Robot#error` shows them.
    getter error : String?

    def initialize(source : String)
      @program = Compiler::Program.new(source)
      @kid_cache = [] of Array(Int32)?
      @text_cache = [] of String?
      @string_cache = [] of String?
      @body_cache = [] of Array(Int32)?
      @args_cache = [] of Array(Int32)?
      @function_cache = [] of StepFunction?
      if (parse_error = Compiler::Parser.try_parse(@program))
        @error = parse_error.message
        return
      end
      size = @program.size
      @kid_cache = Array(Array(Int32)?).new(size, nil)
      @text_cache = Array(String?).new(size, nil)
      @string_cache = Array(String?).new(size, nil)
      @body_cache = Array(Array(Int32)?).new(size, nil)
      @args_cache = Array(Array(Int32)?).new(size, nil)
      @function_cache = Array(StepFunction?).new(size, nil)
      problems = Compiler::Checker.check(@program)
      @error = problems.map(&.to_s).join("; ") unless problems.empty?
    end

    def kids(i : Int32) : Array(Int32)
      @kid_cache[i] ||= @program.children(i)
    end

    def text(i : Int32) : String
      @text_cache[i] ||= @program.lexeme(i)
    end

    def string_literal(i : Int32) : String
      @string_cache[i] ||= @program.value(i)[1...-1]
    end

    def body_of(block : Int32) : Array(Int32)
      @body_cache[block] ||= kids(block).select { |i| @program.type(i) == Type::Statement }
    end

    # A call's argument nodes: its children from `from` on, without
    # parentheses and commas.
    def call_args(i : Int32, from : Int32) : Array(Int32)
      @args_cache[i] ||= kids(i)[from..].reject { |k| @program.type(k).in?(Type::OpenParen, Type::CloseParen, Type::Comma) }
    end

    @compilable : Bool? = nil
    @function_names : Array(String)? = nil

    def compilable? : Bool
      compilable = @compilable
      return compilable unless compilable.nil?
      @compilable = @error.nil? && Compiler::WASM_Emitter.resumable_problem(@program).nil?
    end

    def function_names : Array(String)
      @function_names ||= kids(@program.root).select { |s| @program[s].rule == :def }.map { |s| text(kids(kids(s)[0])[1]) }
    end

    def function_arity(name : String) : Int32
      kids(@program.root).each do |stmt|
        next unless @program[stmt].rule == :def
        fn = function(stmt)
        return fn.params.size if fn && fn.name == name
      end
      0
    end

    # The function a `def` statement defines, or nil if it names none.
    def function(stmt : Int32) : StepFunction?
      @function_cache[stmt] ||= begin
        names = kids(kids(stmt)[0]).select { |i| @program.type(i) == Type::Identifier }.map { |i| text(i) }
        names.empty? ? nil : StepFunction.new(names[0], names[1..], stmt)
      end
    end
  end

  class Field
    # `run`'s non-fiber twin: drives every robot with `Robot#step!`
    # instead of `Robot#cycle`, otherwise identical (same physics, same
    # frame recording, same cycle/motion accounting). Used by
    # `src/browser.cr`'s `crd_battle` and the CGI's `run_match` on wasm32;
    # spec/step_parity_spec.cr holds it to `run`'s matches.
    def run_stepwise : self
      @robots.each(&.start_stepwise)
      if (positions = @positions)
        positions.each_with_index { |(x, y), i| place(i, x, y) if i < @robots.size }
      else
        rand_pos
      end
      record(0)
      movement = MOTION_CYCLES
      c = 0_i64
      every = Math.max(1_i64, (@limit // MOTION_CYCLES) // @max_frames)
      updates = 0_i64
      # `count`, not `active.size`: `active` builds an array every cycle
      while @robots.count(&.active) > 1 && c < @limit
        @current_cycle = c + (MOTION_CYCLES - movement) + 1
        @robots.each { |r| r.step! if r.active }
        movement -= 1
        if movement == 0
          c += MOTION_CYCLES
          movement = MOTION_CYCLES
          move_robots
          move_missiles
          count_missiles
          updates += 1
          record_after_update(c, updates, every)
        end
      end
      guard = 0
      while @robots.any? { |r| r.missiles.any? { |m| m.stat.flying? } } && guard < 100
        c += MOTION_CYCLES
        move_robots
        move_missiles
        count_missiles
        guard += 1
        record_if_event(c)
      end
      @cycles = c
      record(c)
      @robots.each(&.finish_stepwise)
      self
    end
  end
end
