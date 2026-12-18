defmodule ReviveKbridge.Printers do
  @moduledoc """
  Persistence context for configured Anycubic Kobra printers.
  """

  import Ecto.Query
  alias ReviveKbridge.Repo
  alias ReviveKbridge.Printers.Printer

  def list_printers do
    Repo.all(from p in Printer, order_by: [asc: p.moonraker_port, asc: p.id])
  end

  def list_enabled_printers do
    Repo.all(from p in Printer, where: p.enabled == true, order_by: [asc: p.moonraker_port, asc: p.id])
  end

  def get_printer(id), do: Repo.get(Printer, id)
  def get_printer!(id), do: Repo.get!(Printer, id)

  def create_printer(attrs) do
    %Printer{}
    |> Printer.changeset(attrs)
    |> Repo.insert()
  end

  def update_printer(%Printer{} = printer, attrs) do
    printer
    |> Printer.changeset(attrs)
    |> Repo.update()
  end

  def delete_printer(%Printer{} = printer) do
    Repo.delete(printer)
  end

  def change_printer(%Printer{} = printer, attrs \\ %{}) do
    Printer.changeset(printer, attrs)
  end

  def next_available_moonraker_port(base_port \\ 7125) do
    used =
      Repo.all(from p in Printer, select: p.moonraker_port)
      |> MapSet.new()

    Stream.iterate(base_port, &(&1 + 1))
    |> Enum.find(&(not MapSet.member?(used, &1)))
  end
end
