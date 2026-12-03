defmodule Rail.Issues.Schemas.ChatMessageTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.ChatMessage
  alias Rail.Issues.Schemas.Issue
  alias Rail.Users.Schemas.User

  test "a person's line keeps its pictures, and with one needs no words" do
    assert %Ecto.Changeset{
             valid?: true,
             data: %ChatMessage{issue_id: "iss_1", user_id: "usr_1", author: :person, text: "", images: ["a.png"]}
           } = ChatMessage.person_changeset(%Issue{id: "iss_1"}, %User{id: "usr_1"}, %{"text" => nil}, ["a.png"])
  end

  test "a line with neither words nor pictures is refused" do
    assert %{text: ["can't be blank"]} =
             errors_on(ChatMessage.person_changeset(%Issue{id: "iss_1"}, %User{id: "usr_1"}, %{"text" => "  "}))
  end
end
