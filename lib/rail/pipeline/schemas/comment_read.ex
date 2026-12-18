defmodule Rail.Pipeline.Schemas.CommentRead do
  @moduledoc """
  One comment on a task that one person has marked read. Only `Rail.Pipeline.set_comments_read/4` writes these,
  in bulk.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Users.Schemas.User

  @primary_key {:id, UXID, autogenerate: true, prefix: "crd"}
  schema "comment_reads" do
    field :comment_id, :string

    belongs_to :task, Task
    belongs_to :user, User

    timestamps()
  end
end
