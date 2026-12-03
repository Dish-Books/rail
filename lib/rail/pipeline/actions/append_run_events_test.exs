defmodule Rail.Pipeline.Actions.AppendRunEventsTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Tools.Schemas.OsProcess

  setup do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: UXID.generate!(prefix: "rol"),
        status: :running,
        started_at: DateTime.utc_now()
      })

    %{run: run}
  end

  test "appends the lines in order against the process that wrote them", %{run: run} do
    %OsProcess{id: os_process_id} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: "/tmp/append_run_events.ndjson",
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    Pipeline.append_run_events(run.id, os_process_id, ["one", "two"])

    assert [%{line: "one", os_process_id: ^os_process_id}, %{line: "two", os_process_id: ^os_process_id}] =
             Pipeline.list_run_events(run)
  end

  test "a batch too big for one insert is written whole and in order", %{run: run} do
    lines = Enum.map(1..12_000, &"line #{&1}")

    Pipeline.append_run_events(run.id, nil, lines)

    assert Enum.map(Pipeline.list_run_events(run), & &1.line) == lines
  end

  test "a line with no process belongs to the run alone", %{run: run} do
    Pipeline.append_run_events(run.id, nil, ["[rail] between turns"])

    assert [%{line: "[rail] between turns", os_process_id: nil}] = Pipeline.list_run_events(run)
  end

  test "broadcasts the batch on the run topic", %{run: %Run{id: run_id}} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

    entries = Pipeline.append_run_events(run_id, nil, ["broadcast me"])

    assert_receive {:run_events, ^run_id, ^entries}
  end

  test "a picture in a line is written without its base64", %{run: %Run{id: run_id} = run} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")
    png = Base.encode64(:crypto.strong_rand_bytes(3_000))

    line =
      Jason.encode!(%{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "tool_use_id" => "toolu_01",
              "type" => "tool_result",
              "content" => [
                %{"type" => "image", "source" => %{"type" => "base64", "data" => png, "media_type" => "image/png"}},
                %{"type" => "text", "text" => "Took a screenshot"}
              ]
            }
          ]
        },
        "tool_use_result" => [%{"type" => "image", "data" => png, "mimeType" => "image/png"}]
      })

    Pipeline.append_run_events(run_id, nil, [line, ~s({"data":"c2hvcnQ="})])

    assert [%{line: written}, %{line: ~s({"data":"c2hvcnQ="})}] = Pipeline.list_run_events(run)
    refute written =~ png

    assert %{
             "message" => %{
               "content" => [%{"content" => [%{"source" => %{"data" => "omitted"}}, %{"text" => "Took a screenshot"}]}]
             },
             "tool_use_result" => [%{"data" => "omitted"}]
           } = Jason.decode!(written)

    assert_receive {:run_events, ^run_id, [%{line: ^written}, _short]}
  end

  test "an image the Read tool opened is written without its base64", %{run: %Run{id: run_id} = run} do
    png = Base.encode64(:crypto.strong_rand_bytes(3_000))

    line =
      Jason.encode!(%{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "tool_use_id" => "toolu_02",
              "type" => "tool_result",
              "content" => [%{"type" => "image", "source" => %{"type" => "base64", "data" => png}}]
            }
          ]
        },
        "tool_use_result" => %{"type" => "image", "file" => %{"base64" => png, "type" => "image/png"}}
      })

    Pipeline.append_run_events(run_id, nil, [line, ~s({"base64":"c2hvcnQ="})])

    assert [%{line: written}, %{line: ~s({"base64":"c2hvcnQ="})}] = Pipeline.list_run_events(run)
    refute written =~ png

    assert %{
             "message" => %{"content" => [%{"content" => [%{"source" => %{"data" => "omitted"}}]}]},
             "tool_use_result" => %{"file" => %{"base64" => "omitted", "type" => "image/png"}}
           } = Jason.decode!(written)
  end

  test "an empty batch writes and broadcasts nothing", %{run: %Run{id: run_id} = run} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

    assert [] = Pipeline.append_run_events(run_id, nil, [])
    assert [] = Pipeline.list_run_events(run)
    refute_receive {:run_events, ^run_id, _entries}
  end
end
