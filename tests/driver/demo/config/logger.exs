import Config

import_config "config.exs"

# Applied when Logger starts, which it does again when the app under test
# starts (mix app.start stops it first): never while the VM keeps the Logger
# it booted with.
config :logger, level: :warning
config :logger, :default_handler, level: :error
config :logger, :default_formatter, format: "logged $level: $message\n"
