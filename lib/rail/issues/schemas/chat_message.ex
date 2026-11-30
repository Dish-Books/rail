defmodule Rail.Issues.Schemas.ChatMessage do
  @moduledoc """
  A line in an issue's chat with the agent, before the issue is started.
  """
  use Rail.Schema

  alias Rail.Issues.Schemas.Issue
  alias Rail.Users.Schemas.User

  @primary_key {:id, UXID, autogenerate: true, prefix: "icm"}
  schema "issue_chat_messages" do
    field :author, Ecto.Enum, values: [:person, :agent]
    field :text, :string
    # What the pass changed on the ticket, such as "Edited the title · Changed the estimate".
    field :changes, :string
    # The names of the pictures sent with a person's line, in the record's chat-images folder.
    field :images, {:array, :string}, default: []

    belongs_to :issue, Issue
    belongs_to :user, User

    timestamps()
  end

  @doc """
  A person's line, with the names of the pictures saved for it. With a picture the words may be left out.
  """
  def person_changeset(%Issue{id: issue_id}, %User{id: user_id}, attrs, images \\ []) do
    %__MODULE__{issue_id: issue_id, user_id: user_id, author: :person, text: "", images: images}
    |> cast(attrs, [:text])
    |> then(&if(images == [], do: validate_required(&1, [:text]), else: &1))
    |> update_change(:text, &String.trim(&1 || ""))
    |> validate_length(:text, max: 4000)
  end
end
