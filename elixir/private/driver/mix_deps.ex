defmodule RulesElixir.MixDeps do
  @moduledoc """
  The OTP applications a mix.exs `deps:` list declares in a Mix env.

  One reading of Mix's dependency options, used twice so the two can't
  disagree: the lock's hub repository turns it into `@<hub>//:mix.bzl`
  (hex/project.exs), and `strict_deps` holds a BUILD file to it
  (RulesElixir.DepsCheck).

    * `only:` / `targets:` must include the env / target
    * `app: false` and `compile: false` deps are not applications (heroicons)
    * `runtime: false` deps are needed to compile but not to run
    * the dependency's application name is `app:` when given

  Self-contained on purpose: the repository rule loads this file on its own,
  before the driver is compiled.
  """

  @type t :: %{name: atom, app: atom, runtime?: boolean, path: String.t() | nil}

  @spec declared([tuple], atom, atom) :: [t]
  def declared(deps, env, target) do
    for dep <- deps, {name, opts} = normalize(dep), wanted?(opts, env, target) do
      %{
        name: name,
        app: app_name(name, opts),
        runtime?: Keyword.get(opts, :runtime, true) != false,
        path: Keyword.get(opts, :path)
      }
    end
  end

  defp normalize({name, opts}) when is_atom(name) and is_list(opts), do: {name, opts}
  defp normalize({name, _requirement}) when is_atom(name), do: {name, []}

  defp normalize({name, _requirement, opts}) when is_atom(name) and is_list(opts),
    do: {name, opts}

  defp wanted?(opts, env, target) do
    matches?(opts, :only, env) and matches?(opts, :targets, target) and
      Keyword.get(opts, :app, true) != false and Keyword.get(opts, :compile, true) != false
  end

  defp matches?(opts, key, value) do
    case Keyword.fetch(opts, key) do
      {:ok, allowed} -> value in List.wrap(allowed)
      :error -> true
    end
  end

  defp app_name(name, opts) do
    case Keyword.get(opts, :app) do
      app when is_atom(app) and app not in [nil, true] -> app
      _ -> name
    end
  end
end
