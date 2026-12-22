import Config

# Read at test/run time only: `mix test` loads it after config.exs.
config :demo, region: System.get_env("DEMO_REGION", "local")

config :demo, Demo.Endpoint, http: [port: 4000]
