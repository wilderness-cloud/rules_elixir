import Config

config :helpdesk, Helpdesk.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  database: "helpdesk_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :ash,
  policies: [show_policy_breakdowns?: true],
  keyset_signing_secret: "z346rgE+v8N2AOUbvsIBHXNzQ1Rb/SINGBKzWlTrWYY",
  disable_async?: true
