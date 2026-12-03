defmodule Rail.Repo.Migrations.RemoveScreenshotVersionFromDesignOptions do
  use Ecto.Migration

  def change do
    alter table(:design_options) do
      remove :screenshot_version, :text, null: false, default: ""
    end
  end
end
