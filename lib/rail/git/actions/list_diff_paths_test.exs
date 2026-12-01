defmodule Rail.Git.Actions.ListDiffPathsTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task

  setup do
    %{checkout: checkout} = context = create_task_checkout()
    Map.put(context, :base, checkout |> git!(["rev-parse", "HEAD"]) |> String.trim())
  end

  test "the branch's files since its default branch, or between two commits", %{
    task: task,
    checkout: checkout,
    base: base
  } do
    File.mkdir_p!(Path.join(checkout, "mobile/ios"))
    File.write!(Path.join(checkout, "mobile/ios/Bill.swift"), "struct Bill {}\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "--quiet", "-m", "the iOS screen"])
    ios = checkout |> git!(["rev-parse", "HEAD"]) |> String.trim()
    File.write!(Path.join(checkout, "web.ex"), "defmodule Web, do: nil\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "--quiet", "-m", "the web page"])

    assert {:ok, ["mobile/ios/Bill.swift", "web.ex"]} = Git.list_diff_paths(task, :base)
    assert {:ok, ["web.ex"]} = Git.list_diff_paths(task, ios)
    assert {:ok, ["mobile/ios/Bill.swift"]} = Git.list_diff_paths(task, base, ios)
  end

  test "a commit git does not know, or no repository, is unreadable", %{task: task} do
    assert {:error, :unreadable} = Git.list_diff_paths(task, String.duplicate("0", 40))

    File.rm_rf!(Task.repo_path(task))
    assert {:error, :unreadable} = Git.list_diff_paths(task, :base)
  end
end
