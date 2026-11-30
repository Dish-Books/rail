defmodule Rail.Support.Schemas.ChatMessage do
  @moduledoc """
  A line in a conversation's chat with the support agent.
  """
  use Rail.Schema

  alias Rail.Support.Schemas.Conversation
  alias Rail.Users.Schemas.User

  @primary_key {:id, UXID, autogenerate: true, prefix: "sct"}
  schema "support_chat_messages" do
    field :author, Ecto.Enum, values: [:person, :agent]
    field :text, :string
    # What a pass changed in the draft, such as "Edited the reply · Added item 3".
    field :changes, :string
    # The names of the pictures sent with a person's line, in the record's chat-images folder.
    field :images, {:array, :string}, default: []

    belongs_to :conversation, Conversation
    belongs_to :user, User

    timestamps()
  end

  @doc """
  A person's line, with the names of the pictures saved for it. With a picture the words may be left out.
  """
  def person_changeset(%Conversation{id: conversation_id}, %User{id: user_id}, attrs, images \\ []) do
    %__MODULE__{conversation_id: conversation_id, user_id: user_id, author: :person, text: "", images: images}
    |> cast(attrs, [:text])
    |> then(&if(images == [], do: validate_required(&1, [:text]), else: &1))
    |> update_change(:text, &String.trim(&1 || ""))
    |> validate_length(:text, max: 4000)
  end
end
