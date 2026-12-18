defmodule Rail.Pipeline.Utils.WriteDocumentVersion do
  @moduledoc false

  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Adds a version of `task`'s document from `attrs` when `before` and `now` differ. Returns `:ok`.
  """
  def write_document_version(%Task{}, same, same, _attrs), do: :ok

  def write_document_version(%Task{} = task, _before, _now, attrs) do
    {:ok, _version} = task |> DocumentVersion.changeset(attrs) |> Repo.insert()
    :ok
  end
end
