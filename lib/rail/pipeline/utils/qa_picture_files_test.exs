defmodule Rail.Pipeline.Utils.QaPictureFilesTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Storage.Clients.ObjectStorage

  setup %{project: project} do
    task = learnings_task(project, "QPF-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    %{task: task, at: &Path.join([task.scratch_path, "qa", &1])}
  end

  test "a turn reads each screen's picture and each QA shot at its path in the QA folder, from the bucket", %{
    task: task,
    at: at
  } do
    for {platform, file} <- [{:web, "screens/toolbar/1.jpg"}, {:ios, "ios/screens/ios-toolbar/2.jpg"}] do
      Repo.insert!(%Screen{
        task_id: task.id,
        platform: platform,
        key: file |> Path.dirname() |> Path.basename(),
        label: "Toolbar",
        file: file,
        taken_at: DateTime.utc_now()
      })
    end

    Repo.insert!(%QaShot{task_id: task.id, file: "shots/saved-bill-3.jpg"})
    Repo.insert!(%QaShot{task_id: task.id, file: "shots/gone-4.jpg"})
    prefix = "/rail_bucket/tasks/#{task.id}/qa/"

    Req.Test.stub(ObjectStorage, fn conn ->
      case String.replace_prefix(conn.request_path, prefix, "") do
        "shots/gone-4.jpg" -> Plug.Conn.send_resp(conn, 404, "")
        file -> Plug.Conn.send_resp(conn, 200, "jpeg of #{file}")
      end
    end)

    files = Map.new(Pipeline.read_turn_files(Pipeline.list_turn_files(task)), &{&1.path, &1})

    assert %{data: "jpeg of screens/toolbar/1.jpg", mode: 0o644} = files[at.("screens/toolbar/1.jpg")]
    assert %{data: "jpeg of ios/screens/ios-toolbar/2.jpg"} = files[at.("ios/screens/ios-toolbar/2.jpg")]
    assert %{data: "jpeg of shots/saved-bill-3.jpg"} = files[at.("shots/saved-bill-3.jpg")]
    refute Map.has_key?(files, at.("shots/gone-4.jpg"))
  end
end
