defmodule Rail.Repo.Migrations.AddImagesToChatMessages do
  @moduledoc false
  use Ecto.Migration

  def change do
    for table <- [:issue_chat_messages, :support_chat_messages, :triage_chat_messages] do
      alter table(table) do
        add :images, {:array, :text}, null: false, default: []
      end
    end
  end
end
