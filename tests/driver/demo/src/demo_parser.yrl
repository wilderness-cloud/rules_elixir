Nonterminals sum.
Terminals int '+'.
Rootsymbol sum.

sum -> int : value('$1').
sum -> int '+' sum : value('$1') + '$3'.

Erlang code.

value({int, _, V}) -> V.
