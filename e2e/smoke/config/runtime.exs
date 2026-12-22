import Config

config :hello, from: System.get_env("HELLO_FROM", "rules_elixir")
