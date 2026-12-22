"""Unit tests for the mix.lock reader (//elixir/private:mix_lock.bzl)."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:mix_lock.bzl", "lock_entries", "parse_mix_lock")

# Entries as Mix writes them: a Hex package with an optional dep, a rebar3
# one, a git dep with options, and a Hex package locked under another name.
_LOCK = """\
%{
  "decimal": {:hex, :decimal, "3.1.1", "430d87b04011ce6cbd4fd205be758311a81f87d552d40904abd00f015935b1d0", [:mix], [], "hexpm", "c5f25f2ced74a0587d03e6023f595db8e924c9d3922c8c8ffd9edfc4498cf1f6"},
  "heroicons": {:git, "https://github.com/tailwindlabs/heroicons.git", "0435d4ca364a608cc75e2f8683d374e55abbae26", [tag: "v2.2.0", sparse: "optimized", depth: 1]},
  "jason": {:hex, :jason, "1.4.5", "2e3a008590b0b8d7388c20293e9dcc9cf3e5d642fd2a114e4cbbb52e595d940a", [:mix], [{:decimal, "~> 1.0 or ~> 2.0 or ~> 3.0", [hex: :decimal, repo: "hexpm", optional: true]}], "hexpm", "b0c823996102bcd0239b3c2444eb00409b72f6a140c1950bc8b457d836b30684"},
  "my_json": {:hex, :jason, "1.4.5", "2e3a008590b0b8d7388c20293e9dcc9cf3e5d642fd2a114e4cbbb52e595d940a", [:mix], [], "hexpm", "b0c823996102bcd0239b3c2444eb00409b72f6a140c1950bc8b457d836b30684"},
  "telemetry": {:hex, :telemetry, "1.4.2", "a0cb522801dffb1c49fe6e30561badffc7b6d0e180db1300df759faa22062855", [:rebar3], [], "hexpm", "928f6495066506077862c0d1646609eed891a4326bee3126ba54b60af61febb1"},
}
"""

def _hex_entry_test(ctx):
    env = unittest.begin(ctx)
    jason = lock_entries(_LOCK)["jason"]
    asserts.equals(env, "hex", jason.kind)
    asserts.equals(env, "jason", jason.package)
    asserts.equals(env, "1.4.5", jason.version)
    asserts.equals(env, ["mix"], jason.build_tools)
    asserts.equals(env, ["decimal"], jason.deps)
    asserts.equals(env, ["decimal"], jason.optional)
    asserts.equals(env, "hexpm", jason.repo)

    # The outer checksum (the tarball's), not the inner one.
    asserts.equals(env, "b0c823996102bcd0239b3c2444eb00409b72f6a140c1950bc8b457d836b30684", jason.sha256)
    return unittest.end(env)

hex_entry_test = unittest.make(_hex_entry_test)

def _rebar3_entry_test(ctx):
    env = unittest.begin(ctx)
    telemetry = lock_entries(_LOCK)["telemetry"]
    asserts.equals(env, ["rebar3"], telemetry.build_tools)
    asserts.equals(env, [], telemetry.deps)
    return unittest.end(env)

rebar3_entry_test = unittest.make(_rebar3_entry_test)

def _git_entry_test(ctx):
    env = unittest.begin(ctx)
    heroicons = lock_entries(_LOCK)["heroicons"]
    asserts.equals(env, "git", heroicons.kind)
    asserts.equals(env, "https://github.com/tailwindlabs/heroicons.git", heroicons.url)
    asserts.equals(env, "0435d4ca364a608cc75e2f8683d374e55abbae26", heroicons.rev)
    asserts.equals(env, {"tag": "v2.2.0", "sparse": "optimized", "depth": 1}, heroicons.opts)
    return unittest.end(env)

git_entry_test = unittest.make(_git_entry_test)

def _renamed_package_test(ctx):
    env = unittest.begin(ctx)

    # `{:my_json, hex: :jason}`: the app is named for the dep, the download for the package.
    entry = lock_entries(_LOCK)["my_json"]
    asserts.equals(env, "my_json", entry.app)
    asserts.equals(env, "jason", entry.package)
    return unittest.end(env)

renamed_package_test = unittest.make(_renamed_package_test)

def _literals_test(ctx):
    env = unittest.begin(ctx)
    parsed = parse_mix_lock("""\
# A comment line.
%{
  "a" => [1, -2, true, false, nil, :atom, :"quoted atom", "esc\\"aped"],
  "b" => {:x, [k: :v, n: 3]},
}
""")
    asserts.equals(env, [1, -2, True, False, None, "atom", "quoted atom", "esc\"aped"], parsed["a"])
    asserts.equals(env, ["x", {"k": "v", "n": 3}], parsed["b"])
    return unittest.end(env)

literals_test = unittest.make(_literals_test)

def lock_test_suite(name):
    unittest.suite(
        name,
        hex_entry_test,
        rebar3_entry_test,
        git_entry_test,
        renamed_package_test,
        literals_test,
    )
