defmodule Rail.Pipeline.Schemas.DesignOptionTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.DesignOption

  test "trims what the designer says and drops blank phrases, keeping a cleared field empty" do
    saved = %DesignOption{key: "cards", title: "Cards", summary: "Tiles.", good_at: ["Scans"], assumptions: "Some."}

    changeset =
      DesignOption.changeset(saved, %{
        "title" => " Big cards ",
        "summary" => " Tiles. ",
        "good_at" => nil,
        "costs" => [" Few ", " "],
        "assumptions" => nil
      })

    assert %{title: "Big cards", summary: "Tiles.", good_at: [], costs: ["Few"], assumptions: ""} =
             Ecto.Changeset.apply_changes(changeset)
  end

  test "an option needs a key of lowercase letters, digits and dashes, a title and a summary" do
    changeset = DesignOption.changeset(%DesignOption{}, %{"key" => "Big Cards", "title" => " "})

    assert %{
             key: ["must be lowercase letters, digits and dashes"],
             title: ["can't be blank"],
             summary: ["can't be blank"]
           } = errors_on(changeset)
  end

  test "an option's page and screenshot live under its task in the bucket" do
    assert DesignOption.object_key("tsk_1", "cards", :page) == "tasks/tsk_1/design/cards.html"
    assert DesignOption.object_key("tsk_1", "cards", :screenshot) == "tasks/tsk_1/design/cards.png"
  end
end
