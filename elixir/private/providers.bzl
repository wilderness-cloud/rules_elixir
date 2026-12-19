"""Providers shared by the rules_elixir rules."""

ErlangAppInfo = provider(
    doc = """A compiled OTP application.

`lib_dir` is a tree artifact laid out exactly like an entry of a release's
lib/ (or Mix's _build/<env>/lib/<app>): ebin/ (beams + <app>.app), priv/,
include/. Its basename is the application name, so `code:lib_dir/1` and
`-include_lib("app/include/x.hrl")` resolve through the code path.""",
    fields = {
        "app_name": "string: the OTP application name",
        "version": "string",
        "lib_dir": "File (directory): <app>/{ebin,priv,include}",
        "transitive_lib_dirs": "depset[File]: lib dirs of this app and everything it needs at compile time",
        "runtime_apps": "depset[struct(app_name, version, lib_dir)]: this app and its runtime closure (what a release ships)",
    },
)

ElixirConfigInfo = provider(
    doc = "Compile-time application config: config/config.exs and everything it imports.",
    fields = {
        "entry": "File | None: the config script (config/config.exs)",
        "files": "depset[File]: every config script (imports resolve relative to entry)",
        "runtime": "File | None: config/runtime.exs, evaluated at release boot",
    },
)
