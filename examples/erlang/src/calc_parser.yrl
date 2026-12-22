Nonterminals expr.
Terminals int '+' '-' '*' '/' '(' ')'.
Rootsymbol expr.

Left 100 '+'.
Left 100 '-'.
Left 200 '*'.
Left 200 '/'.

expr -> expr '+' expr : {'+', '$1', '$3'}.
expr -> expr '-' expr : {'-', '$1', '$3'}.
expr -> expr '*' expr : {'*', '$1', '$3'}.
expr -> expr '/' expr : {'/', '$1', '$3'}.
expr -> '(' expr ')' : '$2'.
expr -> int : value('$1').

Erlang code.

value({int, _Line, Value}) -> Value.
