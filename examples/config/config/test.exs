import Config

config :flags, greeting: "hello from test"

# Only warnings and errors during tests, as a Phoenix app has it. Logger
# applies it when it starts again with the app (mix app.start).
config :logger, level: :warning
