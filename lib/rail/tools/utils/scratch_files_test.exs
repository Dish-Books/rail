defmodule Rail.Tools.Utils.ScratchFilesTest do
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.ScratchFiles

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task

  test "a turn file carries its bytes, or names its object, cap and CI run, and the system prompt is written at its file" do
    stub(Pipeline, :list_turn_files, fn %Task{} ->
      [
        %{path: "/s/reports/qa.md", data: "report", mode: 0o644},
        %{path: "/s/qa/shot.jpg", object: "tasks/t/qa/shot.jpg", mode: 0o644},
        %{path: "/s/ticket-files/spec.pdf", object: "i/spec.pdf", max_bytes: 10, mode: 0o644},
        %{path: "/s/streams/ci.log", ci_output: "proc_1", mode: 0o644}
      ]
    end)

    spec = %{"args" => ["-p", "Go.", "--append-system-prompt-file", "/s/prompt.md"], "system_prompt" => "Be brief."}

    assert scratch_files(%Task{}, spec) == [
             %{"path" => "/s/prompt.md", "data" => Base.encode64("Be brief."), "mode" => 0o644},
             %{"path" => "/s/reports/qa.md", "data" => Base.encode64("report"), "mode" => 0o644},
             %{"path" => "/s/qa/shot.jpg", "object" => "tasks/t/qa/shot.jpg", "mode" => 0o644},
             %{"path" => "/s/ticket-files/spec.pdf", "object" => "i/spec.pdf", "max_bytes" => 10, "mode" => 0o644},
             %{"path" => "/s/streams/ci.log", "ci_output" => "proc_1", "mode" => 0o644}
           ]
  end
end
