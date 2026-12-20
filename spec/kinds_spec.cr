require "./spec_helper"

# src/compiler/kinds.cr: true/false and numbers never meet, as in Crystal.
private def problems(source : String) : Array(String)
  CrystalRobots::Compiler::Checker.check(CrystalRobots::Compiler::Parser.new(source).program).map(&.to_s)
end

describe CrystalRobots::Compiler::Kinds do
  it "refuses each place a number and true/false would meet, naming it" do
    {
      "if 5\n  puts 1\nend\n"                                                => "a condition must be true or false; compare the number (for example x != 0), since Crystal counts 0 as true at 1:4",
      "x = (1 > 0) && 2\n"                                                   => "&& needs true or false, not a number at 1:16",
      "x = (1 < 2) == 1\n"                                                   => "== compares true or false with a number; in Crystal they are never equal at 1:5",
      "x = (1 < 2) + 1\n"                                                    => "+ needs a number, not true or false at 1:6",
      "main(\"m\") do\n  x = 1\n  x = 2 > 1\nend\n"                          => "x holds a number, so it can't be given true or false at 3:3",
      "def f(n)\n  if n > 0\n    return 1 > 0\n  end\n  5\nend\nputs f(1)\n" => "def f gives true or false in one place and a number in another; a function gives one kind of value at 1:1",
      "case 1 > 0\nwhen 1\n  puts 2\nend\n"                                  => "this when compares a number with a case on true or false at 2:6",
      "def f(a)\n  a\nend\nputs f(1 < 2)\n"                                  => "an input to f needs a number, not true or false at 4:8",
    }.each do |source, message|
      {source, problems(source)}.should eq({source, [message]})
    end
  end

  it "refuses using what gives no value, where robots would quietly use 0" do
    problems("def f\n  while 1 > 2\n  end\nend\nx = f\n").should eq ["f gives no value, so it can't be used as one here at 5:5"]
    problems("def f\n  if 1 > 2\n    3\n  end\nend\nx = f + 1\n").should eq ["f gives no value, so it can't be used as one here at 6:5"]
    problems("x = sleep\n").should eq ["sleep gives no value, so it can't be used as one here at 1:5"]
    # called as a statement, a function with no value is fine
    problems("def f\n  while 1 > 2\n  end\nend\nf\n").should be_empty
  end

  it "lets a function call one written below it, and settles recursion with a base case" do
    problems("def a\n  b\nend\ndef b\n  damage > 50\nend\nmain(\"m\") do\n  if a\n    puts 1\n  end\nend\n").should be_empty
    problems("def r(n)\n  if n == 0\n    1 > 0\n  else\n    r(n - 1)\n  end\nend\nif r(3)\n  puts 1\nend\n").should be_empty
  end

  it "refuses a recursion that never settles on a value" do
    problems("def f\n  f\nend\nx = f\n").should eq ["def f never settles on a value: every path leads back to calling itself at 1:1"]
    # called only as a statement, it needs no value (it fails at run time instead)
    problems("def f(n)\n  f(n + 1)\nend\nmain(\"R\") do\n  f(1)\nend\n").should be_empty
    # statements after a return don't decide the result
    problems("def g\n  return 1\n  puts 2\nend\nputs g + 1\n").should be_empty
  end

  it "accepts what already means the same in Crystal" do
    problems("x = 6 ^ 3\nputs x\nputs 1 < 2\nputs \"hi\"\nwhile true\n  break\nend\n").should be_empty
  end

  it "checks recursive calls once their kind is known, in any order" do
    problems("def f(n)\n  if n == 0\n    1 > 0\n  else\n    f(n - 1) + 1 > 0\n  end\nend\nputs f(1)\n").should eq ["+ needs a number, not true or false at 5:5"]
    problems("def f\n  f + 1\nend\nputs f\n").should eq ["def f never settles on a value: every path leads back to calling itself at 1:1"]
    # mutual recursion settles from its base case, whichever is written first
    ["def a(n)\n  if n == 0\n    1 > 0\n  else\n    b(n - 1)\n  end\nend\ndef b(n)\n  a(n)\nend\nif b(1)\n  puts 1\nend\n",
     "def b(n)\n  a(n)\nend\ndef a(n)\n  if n == 0\n    1 > 0\n  else\n    b(n - 1)\n  end\nend\nif b(1)\n  puts 1\nend\n"].each do |src|
      problems(src).should be_empty
    end
  end

  it "ignores returns that can never run, and names each place a function mixes kinds" do
    problems("def f\n  return 1\n  return 1 > 0\nend\nputs f + 1\n").should be_empty
    problems("def f(n)\n  if n > 0\n    1 > 0\n  else\n    1\n  end\nend\nf(1)\n").should eq ["def f gives true or false in one place and a number in another; a function gives one kind of value at 1:1"]
  end

  it "keeps strings for puts, and refuses a global declared twice" do
    problems("x = \"a\" == \"a\"\n").should eq ["a string can only be printed with puts at 1:5", "a string can only be printed with puts at 1:12"]
    problems("global(g, 0)\nglobal(g, 1 > 0)\n").should eq ["g is declared twice; declare each global once at 2:1"]
  end

  it "reports what gives no value once, at the right place" do
    problems("if sleep\n  puts 1\nend\n").should eq ["sleep gives no value, so it can't be used as one here at 1:4"]
    problems("x = (sleep)\nputs x\n").should eq ["sleep gives no value, so it can't be used as one here at 1:6"]
  end

  it "refuses each operator given the wrong kind" do
    {
      "x = 1 < (1 > 0)\n"             => "< needs a number, not true or false at 1:10",
      "x = -(1 > 0)\n"                => "- needs a number, not true or false at 1:7",
      "x = 1 > 0\nx += 1\n"           => "+= needs a number, not true or false at 2:1",
      "x = (1 > 0) ^ 1\n"             => "^ needs a number, not true or false at 1:6",
      "global(g, 1 > 0)\nx = g + 1\n" => "+ needs a number, not true or false at 2:5",
      "x = sqrt(1 > 0)\n"             => "sqrt needs a number, not true or false at 1:10",
      "x = drive(1, 2)\n"             => "drive gives no value, so it can't be used as one here at 1:5",
    }.each do |source, message|
      {source, problems(source)}.should eq({source, [message]})
    end
  end
end
