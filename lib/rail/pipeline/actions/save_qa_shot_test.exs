defmodule Rail.Pipeline.Actions.SaveQaShotTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Storage.Clients.ObjectStorage

  setup %{project: project} do
    %{task: learnings_task(project, "SQS-1", :review)}
  end

  test "keeps the picture in the bucket under the task's QA folder, once however often it is saved", %{task: task} do
    path = "/rail_bucket/tasks/#{task.id}/qa/shots/home-1.jpg"

    Req.Test.expect(ObjectStorage, 2, fn %{method: "PUT", request_path: ^path} = conn ->
      assert {:ok, "jpeg", _conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok, %QaShot{id: id, file: "shots/home-1.jpg"}} = Pipeline.save_qa_shot(task, "shots/home-1.jpg", "jpeg")
    assert {:ok, %QaShot{id: ^id}} = Pipeline.save_qa_shot(task, "shots/home-1.jpg", "jpeg")
    assert [%QaShot{id: ^id}] = Repo.all(QaShot)
  end

  test "a bucket that refuses the picture keeps no shot", %{task: task} do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 500, "boom"))

    assert {:error, {:storage_error, 500, "boom"}} = Pipeline.save_qa_shot(task, "shots/home-1.jpg", "jpeg")
    assert [] = Repo.all(QaShot)
  end
end
