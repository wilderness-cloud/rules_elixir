"""A mix.lock reader in pure Starlark.

mix.lock is an Elixir map literal. Starlark has no recursion and no while
loops, so this is a bounded-loop tokenizer feeding an explicit-stack parser.
The grammar is the subset Mix writes: maps (`%{"k": v}` / `k => v`), tuples,
lists, keyword lists (`[hex: :x, optional: true]`), atoms, strings, integers,
booleans and nil.

Values map to Starlark as:
    map / keyword list → dict          tuple / list → list
    atom / string      → string        true/false   → bool, nil → None
"""

_IDENT = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_?!@."
_WS = " \t\r\n"

def _tokenize(s):
    toks = []
    n = len(s)
    i = 0
    for _ in range(n + 1):
        if i >= n:
            break
        c = s[i]
        if c in _WS:
            i += 1
        elif c == "#":
            j = s.find("\n", i)
            i = n if j < 0 else j + 1
        elif c == "%" and i + 1 < n and s[i + 1] == "{":
            toks.append(("open", "map"))
            i += 2
        elif c == "{":
            toks.append(("open", "tuple"))
            i += 1
        elif c == "[":
            toks.append(("open", "list"))
            i += 1
        elif c == "}" or c == "]":
            toks.append(("close", c))
            i += 1
        elif c == ",":
            i += 1
        elif c == "=" and i + 1 < n and s[i + 1] == ">":
            toks.append(("arrow", None))
            i += 2
        elif c == "\"":
            val, i = _read_string(s, i + 1)
            if i + 1 < n and s[i] == ":" and s[i + 1] in _WS:
                toks.append(("key", val))
                i += 1
            else:
                toks.append(("value", val))
        elif c == ":":
            if i + 1 < n and s[i + 1] == "\"":
                val, i = _read_string(s, i + 2)
            else:
                j = i + 1
                for _ in range(n):
                    if j < n and s[j] in _IDENT:
                        j += 1
                    else:
                        break
                val = s[i + 1:j]
                i = j
            toks.append(("value", val))
        elif c in _IDENT or c == "-":
            j = i + 1
            for _ in range(n):
                if j < n and s[j] in _IDENT:
                    j += 1
                else:
                    break
            word = s[i:j]
            i = j
            if i + 1 < n and s[i] == ":" and s[i + 1] in _WS:
                toks.append(("key", word))
                i += 1
            elif word == "true":
                toks.append(("value", True))
            elif word == "false":
                toks.append(("value", False))
            elif word == "nil":
                toks.append(("value", None))
            elif word.lstrip("-").isdigit():
                toks.append(("value", int(word)))
            else:
                toks.append(("value", word))
        else:
            fail("mix.lock: unexpected character {} at offset {}".format(repr(c), i), stack_trace = False)
    return toks

def _read_string(s, i):
    """Reads a double-quoted string body starting at i; returns (value, index after closing quote)."""
    out = []
    n = len(s)
    for _ in range(n):
        if i >= n:
            fail("mix.lock: unterminated string", stack_trace = False)
        c = s[i]
        if c == "\\" and i + 1 < n:
            out.append(s[i + 1])
            i += 2
        elif c == "\"":
            return "".join(out), i + 1
        else:
            out.append(c)
            i += 1
    fail("mix.lock: unterminated string", stack_trace = False)

def _add(frame, value):
    if frame["key"] != None:
        frame["items"].append((frame["key"], value))
        frame["key"] = None
        frame["keyed"] = True
    else:
        frame["items"].append(value)

def _finish(frame):
    if frame["kind"] == "map" or frame["keyed"]:
        return {k: v for k, v in frame["items"]}
    return list(frame["items"])

def parse_mix_lock(content):
    """Parses a mix.lock into {dep_name: [lock tuple elements...]}."""
    stack = [{"kind": "root", "items": [], "key": None, "keyed": False}]
    for kind, val in _tokenize(content):
        if kind == "open":
            stack.append({"kind": val, "items": [], "key": None, "keyed": False})
        elif kind == "close":
            frame = stack.pop()
            _add(stack[-1], _finish(frame))
        elif kind == "key":
            stack[-1]["key"] = val
        elif kind == "arrow":
            stack[-1]["key"] = stack[-1]["items"].pop()
        else:
            _add(stack[-1], val)
    if len(stack) != 1 or len(stack[0]["items"]) != 1:
        fail("mix.lock: unbalanced input", stack_trace = False)
    return stack[0]["items"][0]

def lock_entries(content):
    """Normalises a parsed mix.lock into per-dependency structs.

    Returns:
        dict: app name → struct(kind = "hex" | "git", ...).
    """
    entries = {}
    for name, t in parse_mix_lock(content).items():
        if t[0] == "hex":
            # {:hex, :pkg, "vsn", "inner_checksum", [build_tools], [deps], "repo", "outer_checksum"}
            deps = []
            optional = []
            for d in t[5]:
                # {:dep, "requirement", [hex: :pkg, repo: "hexpm", optional: bool]}
                dep_name = d[0]
                opts = d[2] if len(d) > 2 and type(d[2]) == "dict" else {}
                deps.append(dep_name)
                if opts.get("optional", False):
                    optional.append(dep_name)
            entries[name] = struct(
                kind = "hex",
                app = name,
                package = t[1],
                version = t[2],
                build_tools = t[4],
                deps = deps,
                optional = optional,
                repo = t[6] if len(t) > 6 else "hexpm",
                sha256 = t[7] if len(t) > 7 else "",
            )
        elif t[0] == "git":
            # {:git, "url", "rev", [opts]}
            entries[name] = struct(
                kind = "git",
                app = name,
                url = t[1],
                rev = t[2],
                opts = t[3] if len(t) > 3 and type(t[3]) == "dict" else {},
            )
        else:
            fail("mix.lock: unsupported dependency kind {} for {}".format(t[0], name), stack_trace = False)
    return entries
