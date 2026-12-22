"""Unit tests for host and NIF platform naming."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//elixir/private:repositories.bzl", "PLATFORMS", "host_platform")
load("//elixir/private/hex:recipes.bzl", "MAKE_TRIPLES", "RUSTLER_TRIPLES", "parse_checksum_file")

def _host_platform_test(ctx):
    env = unittest.begin(ctx)

    # repository_ctx.os as each JVM reports it.
    asserts.equals(env, "linux_amd64", host_platform(struct(name = "Linux", arch = "amd64")))
    asserts.equals(env, "linux_arm64", host_platform(struct(name = "linux", arch = "aarch64")))
    asserts.equals(env, "macos_arm64", host_platform(struct(name = "Mac OS X", arch = "aarch64")))
    asserts.equals(env, "macos_amd64", host_platform(struct(name = "Mac OS X", arch = "x86_64")))
    return unittest.end(env)

host_platform_test = unittest.make(_host_platform_test)

def _triples_cover_platforms_test(ctx):
    env = unittest.begin(ctx)

    # Every platform there is an OTP for needs a NIF triple for each precompiler.
    asserts.equals(env, sorted(PLATFORMS.keys()), sorted(RUSTLER_TRIPLES.keys()))
    asserts.equals(env, sorted(PLATFORMS.keys()), sorted(MAKE_TRIPLES.keys()))
    return unittest.end(env)

triples_cover_platforms_test = unittest.make(_triples_cover_platforms_test)

def _parse_checksum_file_test(ctx):
    env = unittest.begin(ctx)
    sums = parse_checksum_file("""\
%{
  "libex_secp256k1-v0.7.4-nif-2.15-aarch64-apple-darwin.so.tar.gz" => "sha256:6d0fbf1a3d4e7a1c19ed2e5a1fa7e3a1b4d2c6f3a8e9b0c1d2e3f4a5b6c7d8e9",
  "lazy_html-nif-2.16-x86_64-linux-gnu-0.1.8.tar.gz" => "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "not-a-checksum.tar.gz" => "md5:abc",
}
""")
    asserts.equals(env, 2, len(sums))
    asserts.equals(
        env,
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        sums["lazy_html-nif-2.16-x86_64-linux-gnu-0.1.8.tar.gz"],
    )
    return unittest.end(env)

parse_checksum_file_test = unittest.make(_parse_checksum_file_test)

def platforms_test_suite(name):
    unittest.suite(
        name,
        host_platform_test,
        triples_cover_platforms_test,
        parse_checksum_file_test,
    )
