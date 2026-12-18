defmodule Rail.Pipeline.Actions.ReadCommentVersions do
  @moduledoc """
  Reads the text a sent comment was left on, and the save that revised it.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Returns `%{shown: version, after: version_or_nil}` for a queued or sent `comment` with a version, or `nil`.
  """
  def read_comment_versions(%Scope{}, %PlanComment{
        status: status,
        task_id: task_id,
        document_version_id: "" <> id,
        updated_at: sent_at
      })
      when status in [:queued, :sent] do
    %DocumentVersion{project_id: project_id} = shown = Repo.get_by!(DocumentVersion, id: id, task_id: task_id)

    after_version =
      Repo.one(
        from v in DocumentVersion,
          where: v.task_id == ^task_id and v.project_id == ^project_id and v.target == ^shown.target,
          where: ^same(:custom_stage, shown.custom_stage),
          where: ^same(:round, shown.round),
          where: v.inserted_at > ^sent_at,
          order_by: [asc: v.inserted_at, asc: v.id],
          limit: 1
      )

    %{shown: shown, after: after_version}
  end

  def read_comment_versions(%Scope{}, %PlanComment{}), do: nil

  defp same(field, nil), do: dynamic([v], is_nil(field(v, ^field)))
  defp same(field, value), do: dynamic([v], field(v, ^field) == ^value)
end
