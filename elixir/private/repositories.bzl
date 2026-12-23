"""Repository rules for the BEAM toolchains.

OTP is prebuilt: for Linux by builds.hex.pm ("bob"), for macOS by
erlef/otp_builds — the same relocatable installations setup-beam and mise
install. Elixir comes from the official precompiled `elixir-otp-<major>.zip`.
All are pinned by sha256.

The Linux tarball is an *uninstalled* tree: its `Install` script only creates
`bin/` (copies of erl/erlc/escript plus the boot files) from templates; the
macOS one is already installed. Either way `erl` locates its root by walking up
from its own path to the `erts-<vsn>` directory, so the installed tree is fully
relocatable — that is what lets it run from a sandbox, a remote executor, or an
OCI layer unchanged.

The rest of this is about Linux only. The macOS build links OpenSSL statically
and otherwise needs just the system's own libraries.

OpenSSL. The crypto NIF links libcrypto.so.3 *dynamically* (bob builds use
the system OpenSSL of the build image, ubuntu-24.04). Left alone it would load
whatever libcrypto the host has — and e.g. Fedora's is built without SM4, so
crypto.so fails with `undefined symbol: EVP_sm4_cbc`. That is host leakage in
every action that touches :crypto (Phoenix, Plug, Postgrex...). So the OTP repo
also unpacks the *same* distro's libssl3t64 (pinned .deb) into
rules_elixir/lib, and `bin/erl` exports it on LD_LIBRARY_PATH (which outranks
crypto.so's baked RUNPATH). The driver removes the variable again once the VM
is up, so child processes never inherit it — ld.so has already cached it.

ncurses. beam.smp itself links libtinfo.so.6 (the shell's line editing). It was
linked against Debian's ncurses, whose symbols are versioned
(NCURSES6_TINFO_5.0.19991023); Fedora's libtinfo carries no symbol versions, so
every VM start prints `libtinfo.so.6: no version information available`. Same
host leakage, same fix: noble's libtinfo6 sits next to libssl in
rules_elixir/lib.
"""

_LD_PATH_SNIPPET = """\
# rules_elixir: the pinned OpenSSL/ncurses (see repositories.bzl) win over the host's.
RULES_ELIXIR_ORIG_LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
LD_LIBRARY_PATH="$ROOTDIR/rules_elixir/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export RULES_ELIXIR_ORIG_LD_LIBRARY_PATH LD_LIBRARY_PATH
"""

def _extract_deb(rctx, urls, sha256, out):
    """Downloads a pinned .deb and unpacks its files into `out`."""
    rctx.download_and_extract(url = urls, sha256 = sha256, type = "deb", output = out)

    # Bazel's deb support yields the inner data archive; unpack it if so.
    for p in rctx.path(out).readdir():
        if p.basename.startswith("data.tar"):
            rctx.extract(p, output = out)
            rctx.delete(p)

def _vendor_deb(rctx, name, urls, sha256, libs):
    """Unpacks a pinned .deb and links `libs` from it into rules_elixir/lib."""
    out = "_" + name
    _extract_deb(rctx, urls, sha256, out)
    libdir = rctx.path("{}/usr/lib/{}".format(out, rctx.attr.libssl_triple))
    if not libdir.exists:
        fail("{} .deb has no usr/lib/{}".format(name, rctx.attr.libssl_triple))
    for lib in libs:
        rctx.symlink(libdir.get_child(lib), "rules_elixir/lib/" + lib)

def _vendor_system_libs(rctx):
    """Vendors the Linux build's system libraries; returns whether it did."""
    if not rctx.attr.libssl_urls:
        return False
    _vendor_deb(rctx, "libssl", rctx.attr.libssl_urls, rctx.attr.libssl_sha256, ["libcrypto.so.3", "libssl.so.3"])
    if rctx.attr.libtinfo_urls:
        _vendor_deb(rctx, "libtinfo", rctx.attr.libtinfo_urls, rctx.attr.libtinfo_sha256, ["libtinfo.so.6"])

    # Every rules_elixir action and test enters through bin/erl.
    content = rctx.read("bin/erl")
    marker = "export EMU\n"
    if marker not in content:
        fail("unexpected layout of bin/erl")
    rctx.file("bin/erl", content.replace(marker, _LD_PATH_SNIPPET + marker, 1), executable = True)
    return True

def _otp_archive_impl(rctx):
    version = rctx.attr.version
    rctx.download_and_extract(
        url = rctx.attr.urls,
        sha256 = rctx.attr.sha256,
        stripPrefix = "" if rctx.attr.installed else "OTP-" + version,
    )

    erts = [p.basename for p in rctx.path(".").readdir() if p.basename.startswith("erts-")]
    if len(erts) != 1:
        fail("OTP {}: expected exactly one erts-* directory, found {}".format(version, erts))
    erts_version = erts[0][len("erts-"):]

    if not rctx.attr.installed:
        # The root passed to Install is only a *fallback* baked into bin/start
        # (which we never use); erl/erlc find their root dynamically.
        res = rctx.execute(["sh", "./Install", "-minimal", str(rctx.path("."))])
        if res.return_code != 0:
            fail("OTP {} Install failed:\n{}\n{}".format(version, res.stdout, res.stderr))

    # rules_elixir/ exists only where libraries were vendored (Linux). An
    # empty glob pattern is an error, so it's in the otp filegroup only then.
    otp_srcs = _OTP_SRCS + (["rules_elixir/**"] if _vendor_system_libs(rctx) else [])

    rctx.file("BUILD.bazel", _OTP_BUILD.format(erts = erts_version, otp_srcs = repr(otp_srcs)))

    rctx.file("otp_info.bzl", "OTP_VERSION = {}\nERTS_VERSION = {}\nOTP_RELEASE = {}\n".format(
        repr(version),
        repr(erts_version),
        repr(version.split(".")[0]),
    ))

    # Not marked reproducible (repo_metadata), though every input is pinned:
    # Install writes this directory's absolute path into bin/start, and the
    # vendored libraries are absolute symlinks into it. Shared through the
    # repo contents cache, they would point into whichever output base
    # fetched it first.

# The otp filegroup's glob, before the vendored libraries (rules_elixir/**).
_OTP_SRCS = [
    "bin/**",
    "erts-*/bin/**",
    "erts-*/lib/**",
    "lib/**",
    "releases/**",
]

_OTP_BUILD = """\
load("@rules_cc//cc:cc_library.bzl", "cc_library")

package(default_visibility = ["//visibility:public"])

exports_files([
    "bin/erl",
    "bin/no_dot_erlang.boot",
    "bin/start_clean.boot",
])

# The runtime installation: erts, every OTP application's ebin/priv/include,
# and the boot files. Erlang *sources* and docs are dropped — nothing reads
# them, and every file here is an action input on every BEAM action.
filegroup(
    name = "otp",
    srcs = glob(
        {otp_srcs},
        exclude = [
            "lib/*/src/**/*.erl",
            "lib/*/doc/**",
            "lib/*/examples/**",
            "lib/*/info",
            "**/*.html",
            "**/*.pdf",
        ],
    ),
)

# erts itself (for copying into a release).
filegroup(
    name = "erts",
    srcs = glob(["erts-{erts}/**"], exclude = ["erts-{erts}/src/**", "erts-{erts}/man/**", "erts-{erts}/doc/**"]),
)

# Headers for NIFs / port drivers: erl_nif.h, erl_driver.h, ei.h.
cc_library(
    name = "erts_headers",
    hdrs = glob(["erts-{erts}/include/**/*.h"]),
    includes = ["erts-{erts}/include"],
)

cc_library(
    name = "ei",
    srcs = ["usr/lib/libei.a"],
    hdrs = glob(["usr/include/*.h"]),
    includes = ["usr/include"],
)
"""

otp_archive = repository_rule(
    implementation = _otp_archive_impl,
    attrs = {
        "version": attr.string(mandatory = True),
        "urls": attr.string_list(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "installed": attr.bool(doc = (
            "The archive holds an installed OTP at its root (erlef/otp_builds), rather than " +
            "an OTP-<version>/ directory whose Install script still has to run (builds.hex.pm)."
        )),
        "libssl_urls": attr.string_list(doc = "libssl3 .deb matching the OTP build image."),
        "libssl_sha256": attr.string(),
        "libssl_triple": attr.string(doc = "Debian multiarch triple (x86_64-linux-gnu)."),
        "libtinfo_urls": attr.string_list(doc = "libtinfo6 .deb matching the OTP build image."),
        "libtinfo_sha256": attr.string(),
    },
)

def _elixir_archive_impl(rctx):
    rctx.download_and_extract(
        url = rctx.attr.urls,
        sha256 = rctx.attr.sha256,
        type = "zip",
    )
    rctx.file("BUILD.bazel", """\
package(default_visibility = ["//visibility:public"])

exports_files(["VERSION"])

# elixir, eex, logger, ex_unit, iex, mix — compiled BEAM, plus the elixir/iex
# launchers a release copies into releases/<vsn>/ (bin/<rel> eval/remote).
filegroup(
    name = "all",
    srcs = glob(["lib/*/ebin/**"]) + [
        "bin/elixir",
        "bin/iex",
    ],
)

# Per-application lib dirs, for releases (lib/<app>-<vsn>).
[
    filegroup(
        name = "lib_" + app,
        srcs = glob(["lib/{}/ebin/**".format(app)]),
    )
    for app in ["elixir", "eex", "logger", "ex_unit", "iex", "mix"]
]
""")
    return rctx.repo_metadata(reproducible = True)

elixir_archive = repository_rule(
    implementation = _elixir_archive_impl,
    attrs = {
        "version": attr.string(mandatory = True),
        "urls": attr.string_list(mandatory = True),
        "sha256": attr.string(mandatory = True),
    },
)

# Every platform there is a prebuilt OTP for; a toolchain is registered for the
# ones elixir.toolchain(otp_sha256 = {...}) declares a checksum for.
#
#   otp_url      the OTP archive
#   installed    see otp_archive
#   constraints  the platform, as constraint labels
#   locale       a UTF-8 locale every such system has
#   triple, lib* the system libraries to vendor (Linux; see the module docstring)
#
# libssl: Ubuntu noble's libssl3t64 — the OpenSSL bob's ubuntu-24.04 OTP builds
# link against. Launchpad's librarian (+files) URLs are permanent; the archive
# pool is a mirror.
_LIBSSL_VERSION = "3.0.13-0ubuntu3.16"

# libtinfo: noble's libtinfo6 (ncurses), which beam.smp links.
_LIBTINFO_VERSION = "6.4+20240113-1ubuntu2"

# make: noble's GNU make, which runs a package's Makefile (nif_make) on a Linux
# exec platform. It needs only glibc, as the OTP builds do.
_MAKE_VERSION = "4.3-4.1build2"

def _macos(arch, cpu):
    return struct(
        otp_url = "https://github.com/erlef/otp_builds/releases/download/OTP-{version}/otp-" + arch + "-apple-darwin.tar.gz",
        installed = True,
        constraints = ["@platforms//os:macos", "@platforms//cpu:" + cpu],
        # Every macOS has this one; C.UTF-8 isn't a given there.
        locale = "en_US.UTF-8",
        triple = "",
        libssl_sha256 = "",
        libssl_urls = [],
        libtinfo_sha256 = "",
        libtinfo_urls = [],
        # Xcode's /usr/bin/make (see make_tool).
        make_sha256 = "",
        make_urls = [],
    )

PLATFORMS = {
    "linux_amd64": struct(
        otp_url = "https://builds.hex.pm/builds/otp/ubuntu-24.04/OTP-{version}.tar.gz",
        installed = False,
        constraints = ["@platforms//os:linux", "@platforms//cpu:x86_64"],
        locale = "C.UTF-8",
        triple = "x86_64-linux-gnu",
        libssl_sha256 = "219f43b1cd836a4da550938db5fda93160d269d39a4edcf1f1ce698a470db797",
        libssl_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/libssl3t64_{}_amd64.deb".format(_LIBSSL_VERSION),
            "https://snapshot.ubuntu.com/ubuntu/20261101T000000Z/pool/main/o/openssl/libssl3t64_{}_amd64.deb".format(_LIBSSL_VERSION),
        ],
        libtinfo_sha256 = "53e1e1753729d04cf65b05e6e58abe06e2bb76cc07eff0e1b2a638a638ca209b",
        libtinfo_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/libtinfo6_{}_amd64.deb".format(_LIBTINFO_VERSION),
            "https://snapshot.ubuntu.com/ubuntu/20261101T000000Z/pool/main/n/ncurses/libtinfo6_{}_amd64.deb".format(_LIBTINFO_VERSION),
        ],
        make_sha256 = "1fe6a815b56c7b6e9ce4086a363f09444bbd0a0d30e230c453d0b78e44b57a99",
        make_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/make_{}_amd64.deb".format(_MAKE_VERSION),
            "https://snapshot.ubuntu.com/ubuntu/20261101T000000Z/pool/main/m/make-dfsg/make_{}_amd64.deb".format(_MAKE_VERSION),
        ],
    ),
    "linux_arm64": struct(
        otp_url = "https://builds.hex.pm/builds/otp/arm64/ubuntu-24.04/OTP-{version}.tar.gz",
        installed = False,
        constraints = ["@platforms//os:linux", "@platforms//cpu:aarch64"],
        locale = "C.UTF-8",
        triple = "aarch64-linux-gnu",
        libssl_sha256 = "8b2dff5ee02f3e1eaaf8106ff372c5ba61b88ee57b7658e163a2de0b90b4956e",
        libssl_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/libssl3t64_{}_arm64.deb".format(_LIBSSL_VERSION),
            "http://ports.ubuntu.com/ubuntu-ports/pool/main/o/openssl/libssl3t64_{}_arm64.deb".format(_LIBSSL_VERSION),
        ],
        libtinfo_sha256 = "e8d06277be81d0f6e7d49ce796a477a9fc88e755bf3048e0afe44fc14a310b72",
        libtinfo_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/libtinfo6_{}_arm64.deb".format(_LIBTINFO_VERSION),
            "http://ports.ubuntu.com/ubuntu-ports/pool/main/n/ncurses/libtinfo6_{}_arm64.deb".format(_LIBTINFO_VERSION),
        ],
        make_sha256 = "3bbbf5d426bc68fc232fc4e20f135aaf3eb76a514839acf82eeffa0dce9c81d4",
        make_urls = [
            "https://launchpad.net/ubuntu/+archive/primary/+files/make_{}_arm64.deb".format(_MAKE_VERSION),
            "http://ports.ubuntu.com/ubuntu-ports/pool/main/m/make-dfsg/make_{}_arm64.deb".format(_MAKE_VERSION),
        ],
    ),
    "macos_amd64": _macos("x86_64", "x86_64"),
    "macos_arm64": _macos("aarch64", "aarch64"),
}

_HOST_OS = {"linux": "linux", "mac os x": "macos"}
_HOST_ARCH = {"aarch64": "arm64", "amd64": "amd64", "arm64": "arm64", "x86_64": "amd64"}

def host_platform(os):
    """The PLATFORMS key of the machine Bazel runs on.

    Args:
        os: a repository_ctx.os.

    Returns:
        string, e.g. "macos_arm64".
    """
    plat = "{}_{}".format(_HOST_OS.get(os.name.lower()), _HOST_ARCH.get(os.arch))
    if plat not in PLATFORMS:
        fail(
            "rules_elixir: no prebuilt OTP for this host ({}/{}); there is one for {}".format(
                os.name,
                os.arch,
                ", ".join(PLATFORMS.keys()),
            ),
            stack_trace = False,
        )
    return plat

def _beam_toolchains_impl(rctx):
    # This module's labels go in as canonical ones (str(Label(...))), which
    # name it whatever a user's MODULE.bazel calls it.
    lines = [
        'load({}, "beam_driver", "beam_runtime", "beam_toolchain")'.format(repr(str(Label("//elixir/private:toolchain.bzl")))),
        "",
        'package(default_visibility = ["//visibility:public"])',
        "",
    ]
    for plat, otp_repo in rctx.attr.otp_repos.items():
        lines.append("""\
# Runs this platform's erl, so it executes on this platform.
beam_driver(
    name = "driver_{plat}",
    otp = "@{otp}//:otp",
    erl = "@{otp}//:bin/erl",
    boot = "@{otp}//:bin/no_dot_erlang.boot",
    elixir = "@{ex}//:all",
    elixir_version_file = "@{ex}//:VERSION",
    locale = "{locale}",
    exec_compatible_with = {constraints},
)

beam_toolchain(
    name = "beam_{plat}",
    otp = "@{otp}//:otp",
    erts = "@{otp}//:erts",
    erl = "@{otp}//:bin/erl",
    boot = "@{otp}//:bin/no_dot_erlang.boot",
    elixir = "@{ex}//:all",
    elixir_version_file = "@{ex}//:VERSION",
    locale = "{locale}",
    otp_version = "{otp_version}",
    elixir_version = "{ex_version}",
    driver = ":driver_{plat}",
)

toolchain(
    name = "{plat}",
    exec_compatible_with = {constraints},
    toolchain = ":beam_{plat}",
    toolchain_type = {toolchain_type},
)

beam_runtime(
    name = "runtime_impl_{plat}",
    otp = "@{otp}//:otp",
    erl = "@{otp}//:bin/erl",
)

toolchain(
    name = "runtime_{plat}",
    target_compatible_with = {constraints},
    toolchain = ":runtime_impl_{plat}",
    toolchain_type = {runtime_toolchain_type},
)

# Runtime pieces for a release built *for* {plat} (erts + NIF headers).
alias(name = "erts_{plat}", actual = "@{otp}//:erts")
alias(name = "otp_{plat}", actual = "@{otp}//:otp")
alias(name = "erts_headers_{plat}", actual = "@{otp}//:erts_headers")
alias(name = "ei_{plat}", actual = "@{otp}//:ei")
alias(name = "erl_{plat}", actual = "@{otp}//:bin/erl")

# make for running a package's Makefile on {plat} (nif_make takes it with
# cfg = "exec", so the select below picks the exec platform's).
alias(name = "make_{plat}", actual = "@{make}//:make")
""".format(
            plat = plat,
            otp = otp_repo,
            make = rctx.attr.make_repos[plat],
            ex = rctx.attr.elixir_repo,
            otp_version = rctx.attr.otp_version,
            ex_version = rctx.attr.elixir_version,
            constraints = repr(PLATFORMS[plat].constraints),
            locale = PLATFORMS[plat].locale,
            toolchain_type = repr(str(Label("//elixir:toolchain_type"))),
            runtime_toolchain_type = repr(str(Label("//elixir:runtime_toolchain_type"))),
        ))

    # Target-platform selection for runtime pieces (release erts, NIF headers),
    # and exec-platform selection for make (whose users build it for exec).
    for kind in ["erts", "otp", "erts_headers", "ei", "erl", "make"]:
        sel = {}
        for plat in rctx.attr.otp_repos:
            sel[str(Label("//elixir/platforms:" + plat))] = ":{}_{}".format(kind, plat)
        lines.append("alias(name = {}, actual = select({}))\n".format(repr(kind), repr(sel)))

    rctx.file("BUILD.bazel", "\n".join(lines))

beam_toolchains = repository_rule(
    implementation = _beam_toolchains_impl,
    attrs = {
        "otp_repos": attr.string_dict(doc = "platform → OTP repo name"),
        "make_repos": attr.string_dict(doc = "platform → make_tool repo name"),
        "elixir_repo": attr.string(),
        "otp_version": attr.string(),
        "elixir_version": attr.string(),
    },
)

def _make_tool_impl(rctx):
    if rctx.attr.urls:
        _extract_deb(rctx, rctx.attr.urls, rctx.attr.sha256, ".")
        binary = "usr/bin/make"
        if not rctx.path(binary).exists:
            fail("rules_elixir: the make .deb ({}) has no {}".format(rctx.attr.urls[0], binary))
    else:
        # macOS: Xcode's (Command Line Tools') GNU make, which every Mac that
        # builds anything has. Apple ships no make as a download.
        binary = "bin/make"
        rctx.symlink("/usr/bin/make", binary)
    rctx.file("BUILD.bazel", """\
alias(
    name = "make",
    actual = {},
    visibility = ["//visibility:public"],
)
""".format(repr(binary)))
    if rctx.attr.urls:
        return rctx.repo_metadata(reproducible = True)
    return None

make_tool = repository_rule(
    implementation = _make_tool_impl,
    doc = "GNU make for nif_make: a pinned .deb on Linux, Xcode's on macOS.",
    attrs = {
        "urls": attr.string_list(),
        "sha256": attr.string(),
    },
)
