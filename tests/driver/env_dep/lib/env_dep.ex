defmodule EnvDep do
  @moduledoc "A dependency that records, at compile time, the env Mix gave it."

  @mix_env Mix.env()
  @os_mix_env System.get_env("MIX_ENV")
  @config_env Application.compile_env(:env_dep, :config_env)

  # As rustler_precompiled reads RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH: from
  # the package's directory, where the compile runs.
  @cache_found (case System.get_env("ENV_DEP_CACHE") do
                  nil -> nil
                  dir -> File.dir?(dir)
                end)

  @doc "{Mix.env(), the MIX_ENV variable, config_env() of the parent's config}"
  def seen, do: {@mix_env, @os_mix_env, @config_env}

  @doc "Whether ENV_DEP_CACHE named a directory, or nil if it was unset"
  def cache_found, do: @cache_found
end
