defmodule RulesElixir.Erlang do
  @moduledoc """
  Compiles Erlang sources with `:compile.file/2` inside the driver VM (no
  `erlc` process per module).

  Ordering is the subtle part, and mirrors what rebar3 / Mix's Erlang compiler
  do: a module whose `-parse_transform`, `-behaviour` or `-compile` attribute
  names another module *in the same application* must be compiled after it,
  and that module must be loadable when it is used. We scan every source with
  `:epp_dodger` (no preprocessing, so it tolerates missing includes) and
  topologically sort.
  """

  def compile([], _ebin, _includes, _opts), do: :ok

  def compile(srcs, ebin, include_dirs, opts) do
    opts = expand_platform_defines(opts)
    by_module = Map.new(srcs, &{Path.basename(&1, ".erl") |> String.to_atom(), &1})
    order = topo_order(by_module, opts)

    src_dirs = srcs |> Enum.map(&Path.dirname/1) |> Enum.uniq()

    # :deterministic keeps the sandbox's absolute paths out of the line table
    # and compile info; RulesElixir.Reproducible scrubs the debug info.
    base =
      [:return_errors, :return_warnings, :deterministic, {:outdir, String.to_charlist(ebin)}] ++
        Enum.map(include_dirs ++ src_dirs, &{:i, String.to_charlist(&1)}) ++
        Enum.map(opts_includes(opts), &{:i, String.to_charlist(Path.expand(&1))}) ++
        Enum.reject(opts, &match?({:i, _}, &1))

    Enum.reduce_while(order, :ok, fn mod, :ok ->
      src = Map.fetch!(by_module, mod)

      case :compile.file(String.to_charlist(src), base) do
        {:ok, _module, warnings} ->
          # Not loaded here: the app's ebin is already on the code path, so a
          # later module's parse transform loads on demand — and eager loading
          # would fire -on_load hooks before their sibling modules exist.
          print_messages(warnings, "warning")
          {:cont, :ok}

        {:error, errors, warnings} ->
          print_messages(warnings, "warning")
          print_messages(errors, "error")
          {:halt, {:error, "Erlang compilation failed: #{src}"}}
      end
    end)
  end

  defp opts_includes(opts), do: for({:i, dir} <- opts, do: to_string(dir))

  defp print_messages(list, kind) do
    for {file, entries} <- list, {loc, mod, desc} <- entries do
      IO.puts(:stderr, "#{file}:#{format_loc(loc)}: #{kind}: #{mod.format_error(desc)}")
    end
  end

  defp format_loc({line, col}), do: "#{line}:#{col}"
  defp format_loc(line), do: "#{line}"

  # rebar3's {platform_define, Regex, Key[, Value]}: defined when the regex
  # matches "<otp_release>-<system_architecture>-<wordsize>".
  defp expand_platform_defines(opts) do
    arch =
      "#{:erlang.system_info(:otp_release)}-#{:erlang.system_info(:system_architecture)}-" <>
        "#{:erlang.system_info({:wordsize, :external}) * 8}"

    Enum.flat_map(opts, fn
      {:platform_define, regex, key} ->
        if Regex.match?(~r/#{regex}/, arch), do: [{:d, key}], else: []

      {:platform_define, regex, key, value} ->
        if Regex.match?(~r/#{regex}/, arch), do: [{:d, key, value}], else: []

      other ->
        [other]
    end)
  end

  defp topo_order(by_module, opts) do
    global =
      for {:parse_transform, m} <- opts, Map.has_key?(by_module, m), do: m

    edges =
      Map.new(by_module, fn {mod, src} ->
        needs = (scan(src) ++ global) |> Enum.filter(&Map.has_key?(by_module, &1)) |> List.delete(mod)
        {mod, Enum.uniq(needs)}
      end)

    {order, _} =
      Enum.reduce(Enum.sort(Map.keys(by_module)), {[], MapSet.new()}, fn mod, acc ->
        visit(mod, edges, acc, MapSet.new())
      end)

    Enum.reverse(order)
  end

  defp visit(mod, edges, {_order, done} = acc, stack) do
    cond do
      MapSet.member?(done, mod) -> acc
      MapSet.member?(stack, mod) -> acc
      true ->
        stack = MapSet.put(stack, mod)

        {order, done} =
          Enum.reduce(Map.get(edges, mod, []), acc, fn dep, acc -> visit(dep, edges, acc, stack) end)

        {[mod | order], MapSet.put(done, mod)}
    end
  end

  defp scan(src) do
    case :epp_dodger.quick_parse_file(String.to_charlist(src)) do
      {:ok, forms} -> Enum.flat_map(forms, &deps_of_form/1)
      _ -> []
    end
  end

  defp deps_of_form({:attribute, _, name, value}) when name in [:behaviour, :behavior] do
    [atom_of(value)] |> Enum.reject(&is_nil/1)
  end

  defp deps_of_form(form) do
    case :erl_syntax.type(form) do
      :attribute ->
        name = :erl_syntax.attribute_name(form)

        case :erl_syntax.type(name) == :atom and :erl_syntax.atom_value(name) do
          b when b in [:behaviour, :behavior] ->
            for arg <- :erl_syntax.attribute_arguments(form) || [],
                :erl_syntax.type(arg) == :atom,
                do: :erl_syntax.atom_value(arg)

          :compile ->
            for arg <- :erl_syntax.attribute_arguments(form) || [],
                term = safe_concrete(arg),
                m <- parse_transforms(term),
                do: m

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp atom_of(a) when is_atom(a), do: a
  defp atom_of(_), do: nil

  defp safe_concrete(tree) do
    :erl_syntax.concrete(tree)
  rescue
    _ -> nil
  end

  defp parse_transforms({:parse_transform, m}) when is_atom(m), do: [m]
  defp parse_transforms(list) when is_list(list), do: Enum.flat_map(list, &parse_transforms/1)
  defp parse_transforms(_), do: []
end
