Definitions.

D = [0-9]
WS = [\s\t\r\n]

Rules.

{D}+ : {token, {int, TokenLine, list_to_integer(TokenChars)}}.
\+ : {token, {'+', TokenLine}}.
\- : {token, {'-', TokenLine}}.
\* : {token, {'*', TokenLine}}.
/ : {token, {'/', TokenLine}}.
\( : {token, {'(', TokenLine}}.
\) : {token, {')', TokenLine}}.
{WS}+ : skip_token.

Erlang code.
