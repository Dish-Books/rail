defmodule Rail.Repo.Migrations.OmitImagesFromRunEvents do
  use Ecto.Migration

  def up do
    execute("""
    UPDATE run_events
    SET line = regexp_replace(line, '"data":"[A-Za-z0-9+/=]{200}[A-Za-z0-9+/=]*"', '"data":"omitted"', 'g')
    WHERE octet_length(line) > 200 AND line LIKE '%"data":"%'
    """)
  end

  def down, do: :ok
end
