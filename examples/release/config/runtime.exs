import Config

config :clock, zone: System.get_env("CLOCK_ZONE", "Etc/UTC")
