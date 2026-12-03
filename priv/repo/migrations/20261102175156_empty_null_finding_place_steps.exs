defmodule Rail.Repo.Migrations.EmptyNullFindingPlaceSteps do
  use Ecto.Migration

  def up do
    execute """
    UPDATE findings
    SET places = (
      SELECT jsonb_agg(
        CASE WHEN place->'steps' = 'null'::jsonb THEN jsonb_set(place, '{steps}', '[]'::jsonb) ELSE place END
        ORDER BY position
      )
      FROM jsonb_array_elements(places) WITH ORDINALITY AS list(place, position)
    )
    WHERE places @> '[{"steps": null}]'
    """
  end

  def down, do: :ok
end
