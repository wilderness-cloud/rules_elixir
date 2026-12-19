"""test_service: a process a test needs running (a database, a cache).

elixir_test starts every service it lists before the VM boots, on ports it
picks itself (no fixed 5432/6379 to collide with a developer's own server or a
parallel test), waits until the first port accepts TCP, exports the service's
connection settings into the test environment, and stops it when the test
exits. Logs land in the test's undeclared outputs.

    test_service(
        name = "cockroach",
        binary = "@multitool//tools/cockroach",
        args = ["start-single-node", "--insecure",
                "--listen-addr=127.0.0.1:${PORT}", "--http-addr=127.0.0.1:${HTTP_PORT}",
                "--store=type=mem,size=1GiB"],
        ports = ["PORT", "HTTP_PORT"],
        exports = {"DATABASE_URL": "postgres://root@127.0.0.1:${PORT}/app_test"},
    )

`${NAME}` placeholders in args/env/exports expand to the chosen ports and to
${TMPDIR} (a private scratch dir for the service).
"""

TestServiceInfo = provider(
    doc = "A process to run alongside a test.",
    fields = {
        "name": "string",
        "binary": "File: the executable",
        "args": "list[string] with ${...} placeholders",
        "env": "dict[string, string]",
        "ports": "list[string]: placeholder names; the first gates readiness",
        "fixed_ports": "dict[string, string]: placeholders pinned to a port instead of a free one",
        "exports": "dict[string, string]: env vars handed to the test",
        "runfiles": "runfiles of the binary and data",
        "startup_timeout": "int seconds",
    },
)

def _test_service_impl(ctx):
    binary = ctx.executable.binary
    runfiles = ctx.runfiles(files = [binary] + ctx.files.data).merge(
        ctx.attr.binary[DefaultInfo].default_runfiles,
    )
    return [TestServiceInfo(
        name = ctx.label.name,
        binary = binary,
        args = ctx.attr.args,
        env = ctx.attr.env,
        ports = ctx.attr.ports,
        fixed_ports = ctx.attr.fixed_ports,
        exports = ctx.attr.exports,
        runfiles = runfiles,
        startup_timeout = ctx.attr.startup_timeout,
    )]

test_service = rule(
    implementation = _test_service_impl,
    attrs = {
        "binary": attr.label(executable = True, cfg = "target", mandatory = True),
        "args": attr.string_list(),
        "env": attr.string_dict(),
        "ports": attr.string_list(default = ["PORT"]),
        "fixed_ports": attr.string_dict(doc = (
            "Pin placeholders to fixed ports (a suite that hardcodes localhost:6381). " +
            "Tag the test `block-network`: on Linux that gives it a private network namespace, " +
            "where nothing else can hold the port. macOS has no such thing, so there the port " +
            "has to be free on the host."
        )),
        "exports": attr.string_dict(),
        "data": attr.label_list(allow_files = True),
        "startup_timeout": attr.int(default = 60),
    },
    provides = [TestServiceInfo],
)

def _sh_quote(s):
    return "'" + s.replace("'", "'\\''") + "'"

def services_script(services):
    """Bash that starts `services` (TestServiceInfo list) and exports their settings.

    Expects `rlocation` style paths: binaries are invoked by short_path from the
    runfiles root of the main repository (the test's working directory).
    """
    if not services:
        return ""
    lines = [
        "_svc_pids=()",
        # ${a[@]+...}: macOS's bash 3.2 calls an empty array unbound under set -u.
        "_svc_cleanup() { for p in ${_svc_pids[@]+\"${_svc_pids[@]}\"}; do kill \"$p\" 2>/dev/null || true; done; wait 2>/dev/null || true; }",
        "trap _svc_cleanup EXIT",
        "_svc_free_port() {",
        "  local p",
        "  for _ in $(seq 1 200); do",
        "    p=$(( (RANDOM % 30000) + 20000 ))",
        "    if ! (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null; then echo $p; return 0; fi",
        "  done",
        "  echo 'no free port' >&2; return 1",
        "}",
        "_svc_wait() {",
        "  local name=$1 port=$2 timeout=$3 pid=$4",
        "  for _ in $(seq 1 $((timeout * 10))); do",
        "    if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then return 0; fi",
        "    if ! kill -0 \"$pid\" 2>/dev/null; then echo \"service $name exited during startup\" >&2; return 1; fi",
        "    sleep 0.1",
        "  done",
        "  echo \"service $name not ready on :$port after ${timeout}s\" >&2; return 1",
        "}",
        "_svc_logs=\"${TEST_UNDECLARED_OUTPUTS_DIR:-${TEST_TMPDIR:-/tmp}}\"",
    ]
    for svc in services:
        n = svc.name.replace("-", "_")
        lines.append("# ── service {} ──".format(svc.name))
        lines.append("TMPDIR_{n}=$(mktemp -d \"${{TEST_TMPDIR:-/tmp}}/svc_{n}.XXXXXX\")".format(n = n))
        subst = ["-e", "s|\\${TMPDIR}|$TMPDIR_" + n + "|g"]
        for port in svc.ports:
            if port in svc.fixed_ports:
                fixed = svc.fixed_ports[port]
                lines.append("{p}_{n}={v}".format(p = port, n = n, v = fixed))
                lines.append(
                    "if (exec 3<>/dev/tcp/127.0.0.1/{v}) 2>/dev/null; then echo \"service {name}: port {v} is already in use (on Linux, tag the test block-network for a private network namespace; on macOS, stop whatever is using it)\" >&2; exit 1; fi".format(v = fixed, name = svc.name),
                )
            else:
                lines.append("{p}_{n}=$(_svc_free_port)".format(p = port, n = n))
            subst += ["-e", "s|\\${" + port + "}|$" + port + "_" + n + "|g"]
        sed = "sed " + " ".join(['"{}"'.format(s) if s != "-e" else s for s in subst])
        lines.append("_svc_expand_{n}() {{ printf '%s' \"$1\" | {sed}; }}".format(n = n, sed = sed))
        args = " ".join(["\"$(_svc_expand_{n} {a})\"".format(n = n, a = _sh_quote(a)) for a in svc.args])
        envs = " ".join(["{k}=\"$(_svc_expand_{n} {v})\"".format(n = n, k = k, v = _sh_quote(v)) for k, v in svc.env.items()])
        lines.append("( cd \"$TMPDIR_{n}\" && exec env {envs} \"$_runfiles_main/{bin}\" {args} ) >\"$_svc_logs/{name}.log\" 2>&1 &".format(
            n = n,
            envs = envs,
            bin = svc.binary.short_path,
            args = args,
            name = svc.name,
        ))
        lines.append("_svc_pids+=($!)")
        lines.append("_svc_wait {name} \"${p}_{n}\" {t} $! || {{ cat \"$_svc_logs/{name}.log\" >&2; exit 1; }}".format(
            name = svc.name,
            p = svc.ports[0],
            n = n,
            t = svc.startup_timeout,
        ))
        for k, v in svc.exports.items():
            lines.append("export {k}=\"$(_svc_expand_{n} {v})\"".format(k = k, n = n, v = _sh_quote(v)))
    return "\n".join(lines) + "\n"
