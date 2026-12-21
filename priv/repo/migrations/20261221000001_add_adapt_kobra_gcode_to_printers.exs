defmodule ReviveKbridge.Repo.Migrations.AddAdaptKobraGcodeToPrinters do
  use Ecto.Migration

  def change do
    alter table(:printers) do
      add :adapt_kobra_gcode, :boolean, null: false, default: true
    end
  end
end
