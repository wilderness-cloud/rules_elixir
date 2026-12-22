defmodule EnvDep do
  @moduledoc "A dependency that records, at compile time, the env Mix gave it."

  @mix_env Mix.env()
  @os_mix_env System.get_env("MIX_ENV")
  @config_env Application.compile_env(:env_dep, :config_env)

  @doc "{Mix.env(), the MIX_ENV variable, config_env() of the parent's config}"
  def seen, do: {@mix_env, @os_mix_env, @config_env}
end
