import Config

config :helpdesk, Helpdesk.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "helpdesk_dev",
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

config :ash,
  policies: [show_policy_breakdowns?: true],
  keyset_signing_secret: "IY2F/azKhF/PUg3Mr87IcgFwQcpAZ9ORYIHOXSzZzBg"
