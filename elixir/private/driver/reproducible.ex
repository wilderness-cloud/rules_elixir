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
  Mix) — changing program constants is not a build tool's call. But such a
  path names the sandbox, which is gone by the time the code runs, and it
  makes the beam differ on every execution. So each module that keeps one
  gets a warning naming it and the path, pointing to the README's "Paths
  fixed at compile time". Source files kept as locations don't count (see
  `warn_sandbox_literals/3`). The build doesn't fail: a path only ever shown
  in a message is harmless.
  """

  @marker "/execroot/_main/"
  # Chunks that hold an external-term-format term which may carry paths.
  @term_chunks [~c"CInf", ~c"Dbgi", ~c"Docs", ~c"ExCk", ~c"Attr"]
  @readme "https://github.com/wilderness-cloud/rules_elixir#paths-fixed-at-compile-time"

  def scrub_ebin(ebin) do
    for beam <- Path.wildcard(Path.join(ebin, "*.beam")), do: scrub_beam(beam)
    :ok
  end

  def scrub_beam(path) do
    beam = String.to_charlist(path)
    {:ok, module, chunks} = :beam_lib.all_chunks(beam)
    warn_sandbox_literals(beam, module, chunks)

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

  # The literal table (LitT) holds the constants the code uses at runtime;
  # compile-time-only uses of __DIR__ (@external_resource, File.read!/1 into
  # an attribute) leave nothing there. Binaries and Latin-1 charlists sit in
  # it as raw bytes, so one :binary.match/2 over a chunk already in memory
  # clears nearly every beam, in microseconds. Only a hit decodes anything.
  #
  # Two kinds of sandbox path can't break anything at runtime, and would make
  # the warning fire across Ecto, Phoenix and Ash, so they don't count:
  #   * source files (.ex, .erl, ...): __ENV__.file kept as a location for
  #     messages (Logger's metadata, Ecto's query expressions), and quoted
  #     code's `keep:` metadata. A module's own source is no runtime input.
  #   * what only __mix_recompile__?/0 uses (embed_templates' root): only
  #     Mix calls it, to decide whether to recompile.
  defp warn_sandbox_literals(beam, module, chunks) do
    with {_, chunk} <- List.keyfind(chunks, ~c"LitT", 0),
         table = literal_table(chunk),
         {_, _} <- :binary.match(table, @marker),
         [_ | _] = paths <- table |> sandbox_paths() |> used_at_runtime(beam) do
      IO.warn(sandbox_warning(module, paths), [])
    end

    :ok
  end

  # OTP 28 and later write it uncompressed, flagged by a zero size word.
  defp literal_table(<<0::32, table::binary>>), do: table
  defp literal_table(<<_size::32, compressed::binary>>), do: :zlib.uncompress(compressed)

  @sources ~w(.ex .exs .erl .hrl .xrl .yrl)

  # <<count::32, (size::32, external term)*>>, as beam_lib reads it.
  defp sandbox_paths(<<_count::32, entries::binary>>) do
    entries
    |> marked_literals()
    |> Enum.uniq()
    |> Enum.reject(&(Path.extname(to_string(&1)) in @sources))
  end

  defp used_at_runtime([], _beam), do: []

  # Disassembled only here, for the few beams still in question.
  defp used_at_runtime(paths, beam) do
    case :beam_disasm.file(beam) do
      {:beam_file, _module, _exports, _attributes, _compile_info, functions} ->
        used =
          for {:function, name, arity, _entry, code} <- functions,
              {name, arity} != {:__mix_recompile__?, 0},
              path <- operand_paths(code),
              into: MapSet.new(),
              do: path

        Enum.filter(paths, &MapSet.member?(used, &1))

      _error ->
        paths
    end
  end

  defp operand_paths({:literal, term}), do: marked_strings(term)
  defp operand_paths(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> operand_paths()
  defp operand_paths([head | tail]), do: operand_paths(head) ++ operand_paths(tail)
  defp operand_paths(_other), do: []

  defp marked_literals(<<size::32, term::binary-size(size), rest::binary>>) do
    if marked?(term),
      do: marked_strings(:erlang.binary_to_term(term)) ++ marked_literals(rest),
      else: marked_literals(rest)
  end

  defp marked_literals(<<>>), do: []

  # The strings in a literal, binaries or charlists, that hold the marker.
  defp marked_strings(bin) when is_binary(bin), do: if(marked?(bin), do: [bin], else: [])

  defp marked_strings(list) when is_list(list) do
    cond do
      not :io_lib.printable_unicode_list(list) -> marked_cons(list)
      marked?(List.to_string(list)) -> [list]
      true -> []
    end
  end

  defp marked_strings(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> marked_cons()
  defp marked_strings(map) when is_map(map), do: map |> :maps.to_list() |> marked_cons()
  defp marked_strings(_other), do: []

  defp marked_cons([head | tail]) when is_list(tail), do: marked_strings(head) ++ marked_cons(tail)
  defp marked_cons([head | tail]), do: marked_strings(head) ++ marked_strings(tail)
  defp marked_cons([]), do: []

  defp marked?(bin), do: :binary.match(bin, @marker) != :nomatch

  defp sandbox_warning(module, paths) do
    """
    #{inspect(module)} keeps a path into the compile sandbox, which is gone when the code runs:

    #{Enum.map_join(paths, "\n", &("    " <> inspect(&1)))}

    __DIR__ or __ENV__.file in a module attribute, or a path built from them \
    at compile time, names the compile action's sandbox. Resolve the path at \
    runtime instead, from the project root or with Application.app_dir/2: \
    #{@readme}\
    """
  end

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
