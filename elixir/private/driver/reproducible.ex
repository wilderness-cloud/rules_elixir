defmodule RulesElixir.Reproducible do
  @moduledoc """
  Makes compiled BEAM files independent of where they were compiled.

  Every compile action runs in a sandbox whose path changes per execution
  (`…/sandbox/linux-sandbox/<n>/execroot/_main/…`), and the compilers record
  the absolute source path in the beam: the compile-info chunk (`source`,
  `outdir`, `{i, …}` options) and the debug info (`file` attributes in the
  abstract code, Elixir's `file` key). Left alone, identical inputs produce
  different outputs on every execution — every downstream action misses the
  cache once any upstream one re-runs, and the build isn't reproducible.

  After compilation each beam's path-carrying term chunks are rewritten:
  any absolute path containing `/execroot/_main/` loses everything up to and
  including that marker, leaving the execroot-relative path
  (`apps/shop/lib/shop/application.ex`,
  `external/<repo>/src/telemetry.erl`). Those are also exactly the paths
  `bazel coverage` reports (LCOV `SF:`) and `--instrumentation_filter` matches.

  Erlang sources are additionally compiled with `:deterministic`, which keeps
  absolute paths out of the line table. Elixir's line table already holds
  cwd-relative paths (`relative_paths: true`).

  Not rewritten: literals in the code itself (a module that stores
  `__DIR__` in a function body keeps the compile-time path, as it would under
  Mix) — changing program constants is not a build tool's call.
  """

  @marker "/execroot/_main/"
  # Chunks that hold an external-term-format term which may carry paths.
  @term_chunks [~c"CInf", ~c"Dbgi", ~c"Docs", ~c"ExCk", ~c"Attr"]

  def scrub_ebin(ebin) do
    for beam <- Path.wildcard(Path.join(ebin, "*.beam")), do: scrub_beam(beam)
    :ok
  end

  def scrub_beam(path) do
    {:ok, _module, chunks} = :beam_lib.all_chunks(String.to_charlist(path))

    {chunks, changed?} =
      Enum.map_reduce(chunks, false, fn
        {id, data} = chunk, changed? when id in @term_chunks ->
          term = :erlang.binary_to_term(data)

          case scrub(term) do
            ^term -> {chunk, changed?}
            new -> {{id, encode(new, data)}, true}
          end

        chunk, changed? ->
          {chunk, changed?}
      end)

    if changed? do
      {:ok, binary} = :beam_lib.build_module(chunks)
      File.write!(path, binary)
    end

    :ok
  end

  # Re-encode the way the compiler did. The loader decodes CInf and Attr
  # itself and rejects a compressed term there (`:badfile`); Dbgi/Docs/ExCk
  # are written compressed. Tag 80 marks a compressed external term.
  defp encode(term, <<131, 80, _::binary>>), do: :erlang.term_to_binary(term, [:deterministic, :compressed])
  defp encode(term, _original), do: :erlang.term_to_binary(term, [:deterministic])

  @doc "Strips `<anything>/execroot/_main/` from every absolute path in `term`."
  def scrub(bin) when is_binary(bin), do: scrub_binary(bin)
  def scrub(list) when is_list(list), do: scrub_list(list)
  def scrub(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> scrub_cons() |> List.to_tuple()
  # Structs are maps here (a struct's defaults sit in its debug info), but
  # Enumerable isn't implemented for them, so take the map apart with :maps;
  # :__struct__ survives the round trip.
  def scrub(map) when is_map(map),
    do: map |> :maps.to_list() |> scrub_cons() |> :maps.from_list()
  def scrub(other), do: other

  defp scrub_binary(<<"/", _::binary>> = bin) do
    case :binary.match(bin, @marker) do
      {pos, len} -> binary_part(bin, pos + len, byte_size(bin) - pos - len)
      :nomatch -> bin
    end
  end

  defp scrub_binary(bin), do: bin

  # Erlang tooling keeps file names as charlists.
  defp scrub_list([?/ | _] = list) do
    if :io_lib.printable_unicode_list(list) do
      string = List.to_string(list)

      case scrub_binary(string) do
        ^string -> list
        relative -> String.to_charlist(relative)
      end
    else
      scrub_cons(list)
    end
  end

  defp scrub_list(list), do: scrub_cons(list)

  # Handles improper lists too.
  defp scrub_cons([head | tail]) when is_list(tail), do: [scrub(head) | scrub_cons(tail)]
  defp scrub_cons([head | tail]), do: [scrub(head) | scrub(tail)]
  defp scrub_cons([]), do: []
end
