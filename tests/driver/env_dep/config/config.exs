import Config

# The parent project's config: Mix loads it, in the parent's env, before it
# compiles any dependency.
config :env_dep, config_env: config_env()
