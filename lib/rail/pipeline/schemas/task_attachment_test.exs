defmodule Rail.Pipeline.Schemas.TaskAttachmentTest do
  use ExUnit.Case, async: true

  alias Rail.Pipeline.Schemas.TaskAttachment

  test "a picture a save names is served by its extension, and any other name is none" do
    uuid = Ecto.UUID.generate()

    assert TaskAttachment.content_type("#{uuid}.png") == "image/png"
    assert TaskAttachment.content_type("#{uuid}.jpg") == "image/jpeg"
    assert TaskAttachment.content_type("#{uuid}.webp") == "image/webp"
    assert TaskAttachment.content_type("notes.txt") == nil
    assert TaskAttachment.content_type("../#{uuid}.png") == nil
  end

  test "a picture lives under its task in the bucket" do
    assert TaskAttachment.object_key("tsk_1", "a.png") == "tasks/tsk_1/attachments/a.png"
  end
end
