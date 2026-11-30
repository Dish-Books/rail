defmodule Rail.ChatImagesTest do
  use ExUnit.Case, async: true

  alias Rail.ChatImages

  setup do
    dir = Path.join([System.tmp_dir!(), "rail-chat-images-test", "#{System.unique_integer([:positive])}"])
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "keeps each picture under a fresh name in the chat folder, in order", %{dir: dir} do
    assert {:ok, [first, second]} =
             ChatImages.save(dir, [%{name: "One.PNG", data: "1"}, %{name: "two.gif", data: "2"}])

    assert first =~ ~r/\A[0-9a-f-]{36}\.png\z/
    assert File.read!(Path.join([dir, "chat-images", first])) == "1"
    assert File.read!(Path.join([dir, "chat-images", second])) == "2"
    assert {:ok, []} = ChatImages.save(dir, [])
  end

  test "writes nothing when any file is not named as a picture", %{dir: dir} do
    assert {:error, :not_an_image} = ChatImages.save(dir, [%{name: "a.png", data: "1"}, %{name: "b.svg", data: "2"}])
    refute File.exists?(dir)
  end

  test "finds only a picture a save wrote", %{dir: dir} do
    {:ok, [png, jpg]} = ChatImages.save(dir, [%{name: "a.png", data: "1"}, %{name: "b.jpg", data: "2"}])

    path = Path.join([dir, "chat-images", png])
    assert {:ok, ^path, "image/png"} = ChatImages.find(dir, png)
    assert {:ok, _path, "image/jpeg"} = ChatImages.find(dir, jpg)
    assert ChatImages.find(dir, "#{Ecto.UUID.generate()}.png") == :error
    assert ChatImages.find(dir, "../chat-images/#{png}") == :error
  end

  test "a line in chat.md is the words, then the path of each picture", %{dir: dir} do
    folder = Path.join(dir, "chat-images")

    assert ChatImages.calculate_body(dir, "Look", ["a.png", "b.png"]) ==
             "Look\n\nImage attached: #{folder}/a.png\nImage attached: #{folder}/b.png"

    assert ChatImages.calculate_body(dir, "", ["a.png"]) == "Image attached: #{folder}/a.png"
    assert ChatImages.calculate_body(dir, "Look", []) == "Look"
  end
end
