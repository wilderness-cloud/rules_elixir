defmodule CalcTest do
  use ExUnit.Case, async: true

  test "precedence and grouping" do
    assert :calc.eval(~c"1 + 2 * 3") == 7
    assert :calc.eval(~c"(1 + 2) * 3") == 9
    assert :calc.eval(~c"7 / 2 - 1") == 2
  end

  test "the leex lexer and yecc parser are separate modules" do
    assert {:ok, [{:int, 1, 42}], 1} = :calc_lexer.string(~c"42")
    assert {:ok, 42} = :calc_parser.parse([{:int, 1, 42}])
  end

  test "the .app comes from src/calc.app.src" do
    Application.load(:calc)
    assert Application.spec(:calc, :vsn) == ~c"0.1.0"
    assert :calc in Application.spec(:calc, :modules)
  end
end
