defmodule Rail.Pipeline.Actions.CreateScreenComment do
  @moduledoc """
  Saves a comment on one screen state Review shot, unsent, for the person writing it, against the state's shot as it
  is now. It can be written from Review on, at Finalize and after the merge too, until the task is cleaned up. A
  comment on a task a teammate marked ready takes the mark off, since its writer wants changes: the task leaves the
  review queue until someone marks it again.
  """

  import Rail.Pipeline.Utils.BroadcastScreenComments
  import Rail.Pipeline.Utils.CommentImages
  import Rail.Pipeline.Utils.UnmarkReady

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Saves `attrs`, the state's `key` and the comment's `body`, as the scope user's comment on `task`.

  Returns `{:ok, comment}`, `{:error, changeset}`, or `{:error, reason}` when the task is cleaned up, has not reached
  Review, or has no shot of that state.

  `images` are the `%{name:, data:}` pictures from the comment's box, saved in the task's attachments folder; with
  any, the body may be blank.
  """
  def create_screen_comment(%Scope{user: %{id: user_id}}, %Task{id: task_id}, attrs, images \\ []) do
    changeset =
      %ScreenComment{task_id: task_id, user_id: user_id} |> with_comment_images(images) |> ScreenComment.changeset(attrs)

    with %Task{cleaned_up_at: nil, stage: stage} = task when stage in [:review, :finalize, :merged] <-
           Repo.get!(Task, task_id),
         key = Ecto.Changeset.get_field(changeset, :key),
         %{label: label, commit: commit} <- Enum.find(Pipeline.list_screens(task), &(&1.key == key)),
         {:ok, changeset} <- put_comment_images(changeset, task, images),
         {:ok, comment} <- changeset |> Ecto.Changeset.change(label: label, commit: commit) |> Repo.insert() do
      :ok = unmark_ready(task)
      broadcast_screen_comments(task_id, user_id)
      {:ok, comment}
    else
      %Task{cleaned_up_at: %DateTime{}} -> {:error, :cleaned_up}
      %Task{stage: stage} -> {:error, {:invalid_stage, stage}}
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end
end
