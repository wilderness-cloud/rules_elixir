"""Public API of rules_elixir."""

load("//elixir/private:beam_app.bzl", _elixir_app = "elixir_app", _erlang_app = "erlang_app")
load("//elixir/private:config.bzl", _elixir_config = "elixir_config")
load("//elixir/private:providers.bzl", _ElixirConfigInfo = "ElixirConfigInfo", _ErlangAppInfo = "ErlangAppInfo")
load("//elixir/private:release.bzl", _ElixirReleaseInfo = "ElixirReleaseInfo", _elixir_release = "elixir_release")
load("//elixir/private:service.bzl", _TestServiceInfo = "TestServiceInfo", _test_service = "test_service")
load(
    "//elixir/private:test.bzl",
    _elixir_format_fix = "elixir_format_fix",
    _elixir_format_test = "elixir_format_test",
    _elixir_iex = "elixir_iex",
    _elixir_run_test = "elixir_run_test",
    _elixir_test = "elixir_test",
    _mix_lock_test = "mix_lock_test",
)

elixir_app = _elixir_app
erlang_app = _erlang_app
elixir_config = _elixir_config
elixir_test = _elixir_test
elixir_run_test = _elixir_run_test
elixir_format_test = _elixir_format_test
elixir_format_fix = _elixir_format_fix
elixir_iex = _elixir_iex
mix_lock_test = _mix_lock_test
elixir_release = _elixir_release
test_service = _test_service

ElixirReleaseInfo = _ElixirReleaseInfo

ErlangAppInfo = _ErlangAppInfo
ElixirConfigInfo = _ElixirConfigInfo
TestServiceInfo = _TestServiceInfo
