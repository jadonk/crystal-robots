require "./spec_helper"
require "./trace_host"

alias W = CrystalRobots::Compiler::WASM_Emitter

# Robots that terminate, exercising every construct the emitter supports.
DIFFERENTIAL = {
  # A function whose last statement is an if or case that runs no branch
  # gives 0, not the value of an earlier statement.
  "if and case with no branch taken, last in a function" => "def test\n  7\n  if 0 > 1\n    9\n  end\nend\ndef test2\n  7\n  case 3\n  when 4\n    9\n  end\nend\ndef test3\n  7\n  if 1 > 0\n    x = 5\n    if 0 > 1\n      9\n    end\n  end\nend\nmain(\"S\") do\n  puts test\n  puts test2\n  puts test3\n  sleep\nend\n",
  # && and || stop early, as in Crystal: a right side with a side effect
  # (a print, a builtin) runs only when the left doesn't decide.
  "&& and || stopping early" => "def hit(n)\n  puts n\n  n\nend\nmain(\"S\") do\n  puts 0 && hit(1)\n  puts 2 && hit(3)\n  puts 4 || hit(5)\n  puts 0 || hit(6)\n  puts 0 && cannon(1, 2)\n  puts 1 || scan(3, 4)\n  puts 1 && scan(5, 6)\n  puts 6 ^ hit(3)\n  puts 0 ^ scan(7, 8)\n  sleep\nend\n",
  "arithmetic"               => <<-ROBOT,
  puts 7 // 2
  puts -7 // 2
  puts 7 % 3
  puts -7 % 3
  puts 7 % -3
  m = -2147483647 - 1
  puts m // -1
  puts m % -1
  puts (3 > 2) && (2 > 3)
  puts (3 > 2) || (2 > 3)
  puts 1 - 2 - 3 * 4 < 5
  ROBOT
  "variables and blocks" => <<-ROBOT,
    C = 10
    global(count, 2)
    main("V") do
      i = 0
      while i < 5
        i += 1
        if i == 2
          puts 20
        elsif i % 2 == 1
          puts i
        else
          Globals.count += i
        end
      end
      until count > 20
        Globals.count *= 2
      end
      puts count
      case count % 3
      when 0
        puts 300
      when 1
        puts 301
      else
        puts 302
      end
      j = 0
      while true
        j += 1
        break
      end
      puts j + C
    end
    ROBOT
  "functions and builtins" => <<-ROBOT,
    SCALE = 100000
    global(d, 0)
    def dist(x1, y1, x2, y2)
      x = x1 - x2
      y = y1 - y2
      sqrt(x * x + y * y)
    end
    def bump(n)
      Globals.d += n
      return d * 2
      puts 999
    end
    def loud
      puts sin(30) + cos(60)
    end
    main("Test") do
      angle = rand(360)
      range = scan(angle, 5)
      if range > 0
        cannon(angle, range)
      end
      drive(90, 40)
      while speed > 0
        loud
      end
      puts dist(loc_x, loc_y, 0, 0)
      puts bump(3)
      puts bump(4)
      puts atan(SCALE) + damage
      sleep
    end
    ROBOT
}

describe "WASM back end" do
  it "stops a robot that divides by zero, as Crystal and the interpreter do" do
    ["puts 7\nputs 5 // 0\nputs 8\n", "puts 7\nx = 5\nx %= 0\nputs 8\n"].each do |source|
      CrystalRobots::Compiler::Interpreter.puts_clear
      expect_raises(CrystalRobots::Compiler::Interpreter::RuntimeError, "division by zero") { CrystalRobots::Compiler.interpret(source) }
      CrystalRobots::Compiler::Interpreter.puts_out.should eq "7"
      # the ordinary web-assembly build traps there, after printing 7
      w = WASMSpec.new(host: TraceHost.new)
      expect_raises(Exception) { w.run(source) }
      w.puts_out.should eq ["7"]
    end
  end

  it "compiles every example robot" do
    Dir.glob("examples/*.cr").sort.each do |file|
      bytes = CrystalRobots::Compiler.compile_to_wasm(File.read(file))
      bytes[0, 4].should eq Bytes[0, 0x61, 0x73, 0x6d]
    end
  end

  it "imports only the builtins a program uses, in a fixed order" do
    e = W.new(CrystalRobots::Compiler::Parser.new("drive(0, 1)\nputs loc_x").program)
    e.importSection.should eq(
      Bytes[2, 36, 3] +
      Bytes[3] + "env".to_slice + Bytes[4] + "puts".to_slice + Bytes[0, 2] +
      Bytes[3] + "env".to_slice + Bytes[5] + "drive".to_slice + Bytes[0, 3] +
      Bytes[3] + "env".to_slice + Bytes[5] + "loc_x".to_slice + Bytes[0, 1])
  end

  it "rejects strings" do
    expect_raises(W::Unsupported, /strings/) do
      CrystalRobots::Compiler.compile_to_wasm("puts \"hi\"")
    end
  end

  DIFFERENTIAL.each do |name, source|
    it "matches the interpreter on #{name}" do
      program = CrystalRobots::Compiler::Parser.new(source).program
      CrystalRobots::Compiler::Checker.check(program).should be_empty
      expected_host = TraceHost.new
      CrystalRobots::Compiler::Interpreter.puts_clear
      CrystalRobots::Compiler::Interpreter.new(program, expected_host, 100_000).run
      expected = CrystalRobots::Compiler::Interpreter.puts_out.lines
      actual_host = TraceHost.new
      w = WASMSpec.new(host: actual_host)
      w.run(source).should eq expected
      actual_host.log.should eq expected_host.log
      expected.should_not be_empty
    end

    it "charges the same cycles as the interpreter on #{name}" do
      program = CrystalRobots::Compiler::Parser.new(source).program
      interpreter = CrystalRobots::Compiler::Interpreter.new(program, TraceHost.new, 1_000_000)
      interpreter.capture = false
      interpreter.run
      w = WASMSpec.new(host: TraceHost.new)
      w.run(source, CrystalRobots::Compiler::Interpreter::Costs.crobots)
      w.ticks.should eq interpreter.steps
      interpreter.steps.should be > 10
    end
  end

  it "leaves cycle accounting out unless asked" do
    program = CrystalRobots::Compiler::Parser.new("puts 1 + 2").program
    plain = W.new(program).to_wasm
    ticking = W.new(program, CrystalRobots::Compiler::Interpreter::Costs.crobots).to_wasm
    String.new(plain).should_not contain "tick"
    String.new(ticking).should contain "tick"
    ticking.size.should be > plain.size
  end
end
