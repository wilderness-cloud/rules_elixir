"""A test's `env` as the launcher exports it.

`env` takes Bazel's location functions, as a native test's does:

    data = ["@multitool//tools/tailwindcss"],
    env = {"MIX_TAILWIND_PATH": "$(rootpath @multitool//tools/tailwindcss)"},

A native test would get `../<repo>/tools/tailwindcss/tailwindcss`, relative to
the directory it starts in. That breaks here: the launcher starts in the main
repository's runfiles directory, but the driver then changes into the project
directory, as `mix test` runs in the project root. So every location function
expands to absolute paths into the runfiles tree, which the launcher resolves
as it starts. In a test the runfiles are the only place a file has, so
`$(rootpath)`, `$(rlocationpath)`, `$(location)` and `$(execpath)` all name the
same path. The rest of a value is shell-expanded, as before (`${TEST_TMPDIR}`).
"""

# Bazel's location functions, and the one each is expanded with. There is no
# exec root when a test runs: $(location) and $(execpath) mean its rootpath.
_FUNCTIONS = {
    "execpath": "rootpath",
    "execpaths": "rootpaths",
    "location": "rootpath",
    "locations": "rootpaths",
    "rlocationpath": "rlocationpath",
    "rlocationpaths": "rlocationpaths",
    "rootpath": "rootpath",
    "rootpaths": "rootpaths",
}

def _shell(text):
    """Text outside location functions: the shell expands it (`${TEST_TMPDIR}`)."""
    return text.replace("\"", "\\\"")

def _literal(text):
    """`text` inside a bash double-quoted word, character for character."""
    for c in ["\\", "\"", "$", "`"]:
        text = text.replace(c, "\\" + c)
    return text

def _words(text):
    """The strings the shell words in `text` stand for.

    Bazel joins the paths a location function expands to with spaces, and
    single-quotes a path that holds a character the shell would interpret.
    """
    words = []
    word = None  # None between words; a '' word is still one
    quoted = False
    escaped = False
    for c in text.elems():
        if quoted:
            if c == "'":
                quoted = False
            else:
                word += c
        elif escaped:
            word = (word or "") + c
            escaped = False
        elif c == "\\":
            escaped = True
        elif c == "'":
            quoted = True
            word = word or ""
        elif c == " ":
            if word != None:
                words.append(word)
            word = None
        else:
            word = (word or "") + c
    if word != None:
        words.append(word)
    return words

def _absolute(function, path):
    """Bash for `path`, which `function` gave, as an absolute path.

    The launcher sets _runfiles_main, the main repository's runfiles directory
    (where it starts), and _runfiles_root, the runfiles tree above it. A
    rootpath is relative to the first (`../<repo>/...` for another
    repository's file), an rlocationpath (`<repo>/...`) to the second.
    """
    if function.startswith("rlocationpath"):
        return "${_runfiles_root}/" + _literal(path)
    if path.startswith("../"):
        return "${_runfiles_root}/" + _literal(path[len("../"):])
    return "${_runfiles_main}/" + _literal(path)

def env_value(value, expand):
    """`value` as the launcher exports it: the inside of `export K="..."`.

    Args:
        value: an `env` value.
        expand: ctx.expand_location over the targets `value` may name:
            "$(rootpath //pkg:file)" -> "pkg/file". A label that isn't one of
            them fails there, with Bazel's message.

    Returns:
        The value with each location function replaced by bash that gives the
        absolute paths (space-separated for the plural forms), and the rest
        left for the shell to expand, as before.
    """
    out = []
    rest = value
    for _ in range(len(value)):  # each turn consumes at least "$("
        start = rest.find("$(")
        if start < 0:
            break
        space = rest.find(" ", start)
        function = rest[start + len("$("):space] if space >= 0 else ""
        if function not in _FUNCTIONS:
            # $(date +%s): the shell's, as before.
            out.append(_shell(rest[:start + len("$(")]))
            rest = rest[start + len("$("):]
            continue
        end = rest.find(")", space)
        if end < 0:
            fail("unterminated $({}) expression in env value {}".format(function, repr(value)))
        expand_as = _FUNCTIONS[function]
        paths = _words(expand("$({} {})".format(expand_as, rest[space + 1:end])))
        out.append(_shell(rest[:start]))
        out.append(" ".join([_absolute(expand_as, p) for p in paths]))
        rest = rest[end + 1:]
    out.append(_shell(rest))
    return "".join(out)
