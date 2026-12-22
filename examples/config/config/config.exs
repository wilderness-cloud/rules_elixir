import Config

config :flags, greeting: "hello"

import_config "#{config_env()}.exs"
