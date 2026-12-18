defmodule Rail.Pipeline.Actions.SetCommentsRead do
  @moduledoc """
  Marks comments on a task read or unread for one person, and tells that person's other tabs.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.CommentRead
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Sets each of `ids` read or unread for the scope's user on `task`, leaving ids already in that state as they are.
  """
  def set_comments_read(%Scope{user: %{id: user_id}}, %Task{id: task_id}, ids, true) when is_list(ids) do
    now = DateTime.utc_now()

    rows =
      for id <- Enum.uniq(ids),
          is_binary(id),
          do: %{
            id: UXID.generate!(prefix: "crd"),
            task_id: task_id,
            user_id: user_id,
            comment_id: id,
            inserted_at: now,
            updated_at: now
          }

    {count, _rows} =
      Repo.insert_all(CommentRead, rows, on_conflict: :nothing, conflict_target: [:task_id, :user_id, :comment_id])

    broadcast(task_id, user_id)
    {:ok, count}
  end

  def set_comments_read(%Scope{user: %{id: user_id}}, %Task{id: task_id}, ids, false) when is_list(ids) do
    ids = Enum.filter(ids, &is_binary/1)

    {count, _rows} =
      Repo.delete_all(
        from r in CommentRead, where: r.task_id == ^task_id and r.user_id == ^user_id and r.comment_id in ^ids
      )

    broadcast(task_id, user_id)
    {:ok, count}
  end

  defp broadcast(task_id, user_id),
    do: Phoenix.PubSub.broadcast(Rail.PubSub, "comment_reads:#{task_id}:#{user_id}", {:comment_reads_changed, task_id})
end
