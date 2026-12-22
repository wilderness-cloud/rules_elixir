-module(calc).

-include("calc.hrl").

-export([eval/1]).

%% Evaluates an integer arithmetic expression: calc:eval("1 + 2 * 3") =:= 7.
-spec eval(string()) -> integer().
eval(Source) when is_list(Source) ->
    {ok, Tokens, _EndLine} = calc_lexer:string(Source),
    {ok, Tree} = calc_parser:parse(Tokens),
    reduce(Tree).

reduce(N) when is_integer(N) -> N;
reduce({'+', A, B}) -> reduce(A) + reduce(B);
reduce({'-', A, B}) -> reduce(A) - reduce(B);
reduce({'*', A, B}) -> reduce(A) * reduce(B);
reduce({'/', A, B}) -> ?DIVIDE(reduce(A), reduce(B)).
