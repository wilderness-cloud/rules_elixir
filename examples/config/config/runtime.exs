import Config

# Read when the system starts (mix test, mix run, a release's boot), never at
# compile time.
config :flags, region: System.get_env("FLAGS_REGION", "local")
