defmodule Helpdesk.Support.SnapshotTest do
  # `mix ash.codegen --check` in small: the newest snapshot codegen committed
  # for tickets has the resource's columns, so a change to the resource
  # without its migration fails here. It reads the snapshots where codegen
  # writes them, under priv/ (BUILD.bazel adds them to the test's data).
  use ExUnit.Case, async: true

  test "the committed tickets snapshot has the resource's columns" do
    assert [_ | _] = snapshots = Path.wildcard("priv/resource_snapshots/repo/tickets/*.json")

    snapshot = snapshots |> Enum.max() |> File.read!() |> JSON.decode!()
    columns = for attribute <- snapshot["attributes"], do: attribute["source"]

    attributes =
      for attribute <- Ash.Resource.Info.attributes(Helpdesk.Support.Ticket),
          do: to_string(attribute.source)

    assert Enum.sort(columns) == Enum.sort(attributes)
  end
end
