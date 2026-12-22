import Config

config :demo, flag: :on

# runtime.exs adds http: [port: ...] to this, as Phoenix 1.8's does; the rest
# must survive (Mix deep-merges runtime config).
config :demo, Demo.Endpoint, render_errors: :kept, http: [ip: :loopback]
