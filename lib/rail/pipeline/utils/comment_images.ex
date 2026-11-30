defmodule Rail.Pipeline.Utils.CommentImages do
  @moduledoc """
  The pictures a comment carries to the agent, kept in the task's attachments folder like the chat's. A comment can be
  pictures alone, so its words are only required when it has none.
  """

  import Ecto.Changeset
  import Rail.Pipeline.Utils.TaskAttachments

  alias Rail.Pipeline.Schemas.Task

  @doc """
  Requires the comment's `body` unless it carries pictures, when a blank one is kept as empty words.
  """
  def validate_comment_body(changeset, others \\ []) do
    if get_field(changeset, :images) in [nil, []] do
      validate_required(changeset, [:body | others])
    else
      changeset
      |> then(&if(get_field(&1, :body) == nil, do: put_change(&1, :body, ""), else: &1))
      |> validate_required(others)
    end
  end

  @doc """
  A new comment with `images`, the `%{name:, data:}` pictures from its box, standing in as its pictures until
  `put_comment_images/3` saves them, so a comment of pictures alone validates.
  """
  def with_comment_images(comment, images), do: %{comment | images: Enum.map(images, & &1.name)}

  @doc """
  Saves `images` into `task`'s attachments folder and puts their stored names on a valid `changeset`; an invalid one
  writes nothing. Returns `{:error, :not_an_image}` when any is not named as a picture.
  """
  def put_comment_images(changeset, %Task{} = task, images) do
    with :ok <- validate_images(images) do
      if changeset.valid? and images != [],
        do: {:ok, put_change(changeset, :images, task |> save_attachments(images) |> Enum.map(& &1.file))},
        else: {:ok, changeset}
    end
  end
end
