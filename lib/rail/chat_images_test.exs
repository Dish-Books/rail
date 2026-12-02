defmodule Rail.ChatImagesTest do
  use Rail.DataCase, async: true

  alias Rail.ChatImages

  setup do
    dir = Path.join([System.tmp_dir!(), "rail-chat-images-test", "#{System.unique_integer([:positive])}"])
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, bucket: stub_bucket()}
  end

  test "keeps each picture in the bucket under the chat and a fresh name, in order", %{bucket: bucket} do
    assert {:ok, [first, second]} =
             ChatImages.save(:issue, "iss_1", [%{name: "One.PNG", data: "1"}, %{name: "two.jpg", data: "2"}])

    assert first =~ ~r/\A[0-9a-f-]{36}\.png\z/

    assert bucket_objects(bucket) == %{
             "chats/issue/iss_1/#{first}" => {"image/png", "1"},
             "chats/issue/iss_1/#{second}" => {"image/jpeg", "2"}
           }

    assert {:ok, []} = ChatImages.save(:support, "cnv_1", [])
  end

  test "keeps nothing when any file is not named as a picture", %{bucket: bucket} do
    assert {:error, :not_an_image} =
             ChatImages.save(:triage, "thr_1", [%{name: "a.png", data: "1"}, %{name: "b.svg", data: "2"}])

    assert bucket_objects(bucket) == %{}
  end

  test "finds only a picture a save kept for that chat" do
    {:ok, [png, jpg]} = ChatImages.save(:triage, "thr_1", [%{name: "a.png", data: "1"}, %{name: "b.jpg", data: "2"}])

    assert ChatImages.find(:triage, "thr_1", png) == {:ok, "image/png", "1"}
    assert ChatImages.find(:triage, "thr_1", jpg) == {:ok, "image/jpeg", "2"}
    assert ChatImages.find(:triage, "thr_2", png) == :error
    assert ChatImages.find(:triage, "thr_1", "#{Ecto.UUID.generate()}.png") == :error
    assert ChatImages.find(:triage, "thr_1", "../thr_1/#{png}") == :error
  end

  test "writes a pass's folder from the bucket, keeping what is already there and leaving out what is gone", %{
    dir: dir
  } do
    {:ok, [kept, cached]} = ChatImages.save(:support, "cnv_1", [%{name: "a.png", data: "1"}, %{name: "b.png", data: "2"}])
    folder = Path.join(dir, "chat-images")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, cached), "on disk")
    gone = "#{Ecto.UUID.generate()}.png"

    assert :ok = ChatImages.write_folder(:support, "cnv_1", dir, [kept, cached, gone, "../escape.png"])

    assert File.read!(Path.join(folder, kept)) == "1"
    assert File.read!(Path.join(folder, cached)) == "on disk"
    assert Enum.sort(File.ls!(folder)) == Enum.sort([kept, cached])
  end

  test "a line in chat.md is the words, then the path of each picture", %{dir: dir} do
    folder = Path.join(dir, "chat-images")

    assert ChatImages.calculate_body(dir, "Look", ["a.png", "b.png"]) ==
             "Look\n\nImage attached: #{folder}/a.png\nImage attached: #{folder}/b.png"

    assert ChatImages.calculate_body(dir, "", ["a.png"]) == "Image attached: #{folder}/a.png"
    assert ChatImages.calculate_body(dir, "Look", []) == "Look"
  end
end
