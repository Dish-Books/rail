defmodule Rail.Support.Actions.SendSupportChat do
  @moduledoc false

  import Rail.Support.Utils.RequestSupportDraft

  alias Rail.ChatImages
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Support.Schemas.ChatMessage
  alias Rail.Support.Schemas.Conversation

  @doc """
  Records the person's chat message and asks for a pass to act on it. `images` are `%{name:, data:}` pictures kept
  for the agent to open; with one, the words may be left out.
  """
  def send_support_chat(%Scope{user: user} = scope, %Conversation{} = conversation, attrs, images \\ []) do
    with true <- Scope.can_access_project?(scope, conversation.project_id) || {:error, :not_found},
         {:ok, files} <- ChatImages.save(Conversation.scratch_path(conversation), images),
         {:ok, message} <- conversation |> ChatMessage.person_changeset(user, attrs, files) |> Repo.insert(),
         {:ok, _conversation} <- request_support_draft(conversation) do
      {:ok, message}
    end
  end
end
