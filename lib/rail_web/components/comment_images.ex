defmodule RailWeb.Components.CommentImages do
  @moduledoc """
  The pictures a comment carries, small under its words, each opening full size in a new tab.
  """
  use RailWeb, :html

  attr :id, :string, required: true
  attr :task_id, :string, required: true, doc: "the task whose attachments folder holds them"
  attr :images, :list, required: true, doc: "their names in that folder"
  attr :class, :any, default: nil

  def comment_images(assigns) do
    ~H"""
    <div
      :if={@images != []}
      id={@id}
      data-qa="comment-images"
      class={["flex flex-wrap gap-2 pt-1", @class]}
    >
      <.image_chip
        :for={file <- @images}
        id={"#{@id}-#{file}"}
        name="Picture sent with the comment"
        src={~p"/tasks/#{@task_id}/attachments/#{file}"}
        removable={false}
      />
    </div>
    """
  end
end
