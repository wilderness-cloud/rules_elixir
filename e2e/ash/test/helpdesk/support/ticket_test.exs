defmodule Helpdesk.Support.TicketTest do
  use ExUnit.Case, async: true

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Helpdesk.Repo)
  end

  test "opens a ticket and reads it back" do
    ticket =
      Helpdesk.Support.Ticket
      |> Ash.Changeset.for_create(:create, %{subject: "Printer on fire"})
      |> Ash.create!()

    assert [%{id: id, subject: "Printer on fire"}] = Ash.read!(Helpdesk.Support.Ticket)
    assert id == ticket.id
  end

  test "requires a subject" do
    assert {:error, %Ash.Error.Invalid{}} =
             Helpdesk.Support.Ticket
             |> Ash.Changeset.for_create(:create, %{})
             |> Ash.create()
  end
end
