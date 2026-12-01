defmodule Rail.Git.Actions.LoadDiffTest do
  use Rail.DataCase, async: true

  import Rail.Git.Utils.HighlightLines

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Users

  setup do
    %{checkout: checkout} = context = create_task_checkout()
    File.write!(Path.join(checkout, "shipped.ex"), "committed\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "committed change"])
    File.write!(Path.join(checkout, "wip.ex"), "uncommitted\n")

    {:ok, reader} =
      Users.register_oauth_user(%{github_id: "gh_load_diff", login: "reader", email: "reader@example.com"})

    Map.put(context, :scope, user_scope(user: reader))
  end

  test "the branch view carries everything the branch did", %{scope: scope, task: task} do
    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert files |> Enum.map(& &1.path) |> Enum.sort() == ["shipped.ex", "wip.ex"]
  end

  # The clone's own main stays where the branch forked; only origin's moves on.
  test "a branch with a newer main merged in shows only what the branch did", %{
    scope: scope,
    project: project,
    task: task,
    checkout: checkout,
    remote: remote
  } do
    File.write!(Path.join(remote, "upstream.ex"), "theirs\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "upstream change"])
    :ok = Git.fetch_default_branch(project, task)
    # The sandbox's checkout fetches what its repository fetched, as `git fetch` there would.
    git!(checkout, ["fetch", "--quiet", "origin"])
    git!(checkout, ["merge", "--no-edit", "origin/main"])

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert files |> Enum.map(& &1.path) |> Enum.sort() == ["shipped.ex", "wip.ex"]
  end

  test "the uncommitted view carries only what is not committed", %{scope: scope, task: task} do
    assert {:ok, [%{path: "wip.ex"}]} = Git.load_diff(scope, task, :uncommitted)
  end

  test "a commit's view holds only what that commit changed, against its first parent", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    File.write!(Path.join(checkout, "shipped.ex"), "committed\nagain\n")
    File.write!(Path.join(checkout, "later.ex"), "defmodule Later do\nend\n")
    git!(checkout, ["add", "shipped.ex", "later.ex"])
    git!(checkout, ["commit", "-m", "later change"])
    File.write!(Path.join(checkout, "later.ex"), "defmodule Later do\n  :moved_on\nend\n")
    sha = checkout |> git!(["rev-parse", "HEAD"]) |> String.trim()

    assert {:ok, [later, shipped]} = Git.load_diff(scope, task, {:commit, sha})

    assert %{path: "later.ex", rows: [_header, %{text: "defmodule Later do", html: html}, %{text: "end"}]} = later
    assert html =~ "l-keyword"
    assert %{path: "shipped.ex", additions: 1, rows: [_header, %{line_kind: :context}, %{text: "again"}]} = shipped
  end

  # A merge's first parent is the branch before it, so its view is what main brought in.
  test "a merge's view is what the default branch brought in", %{
    scope: scope,
    project: project,
    task: task,
    checkout: checkout,
    remote: remote
  } do
    File.write!(Path.join(remote, "upstream.ex"), "theirs\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "upstream change"])
    :ok = Git.fetch_default_branch(project, task)
    # The sandbox's checkout fetches what its repository fetched, as `git fetch` there would.
    git!(checkout, ["fetch", "--quiet", "origin"])
    git!(checkout, ["merge", "--no-edit", "origin/main"])
    sha = checkout |> git!(["rev-parse", "HEAD"]) |> String.trim()

    assert {:ok, [%{path: "upstream.ex", status: :added}]} = Git.load_diff(scope, task, {:commit, sha})
  end

  test "a commit name that is not a commit shows nothing, and is never handed to git as an option", %{
    scope: scope,
    task: task
  } do
    test_pid = self()

    stub(Tools, :run, fn executable, args, opts ->
      send(test_pid, {:ran, args})
      call_original(Tools, :run, [executable, args, opts])
    end)

    assert {:ok, []} = Git.load_diff(scope, task, {:commit, "--output=/tmp/x"})
    assert {:ok, []} = Git.load_diff(scope, task, {:commit, "0000000000"})
    refute_received {:ran, ["diff", "--output=/tmp/x^1" | _rest]}
  end

  test "every file comes back with the rows that draw it", %{scope: scope, task: task} do
    assert {:ok, files} = Git.load_diff(scope, task, :branch)
    shipped = Enum.find(files, &(&1.path == "shipped.ex"))

    assert shipped.additions == 1
    assert shipped.display_path == "shipped.ex"
    assert [%{kind: :hunk_header}, %{kind: :line, line_kind: :added, text: "committed"}] = shipped.rows
  end

  # Deleted lines are highlighted against the old file and added ones against the
  # new, because the two sides interleaved are not code anything can parse.
  test "the rows come back highlighted, each side as its own code", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "thing.ex"), "defmodule Thing do\n  :was\nend\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "thing"])
    File.write!(Path.join(checkout, "thing.ex"), "defmodule Thing do\n  :is\nend\n")

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)
    rows = files |> Enum.find(&(&1.path == "thing.ex")) |> Map.fetch!(:rows)

    assert %{html: was} = Enum.find(rows, &(&1[:line_kind] == :deleted))
    assert %{html: is} = Enum.find(rows, &(&1[:line_kind] == :added))
    assert was =~ ":was"
    assert is =~ ":is"
    assert is =~ "l-string-special-symbol"
  end

  # The highlighter reads a whole file, so a hunk that opens partway through a
  # heredoc must be handed the lines above it.
  test "a hunk that begins inside a heredoc colors its tail as the heredoc and what follows as code", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    doc = ["defmodule Thing do", ~s(  @moduledoc """), "  one", "  two", "  three", "  four"]

    File.write!(
      Path.join(checkout, "thing.ex"),
      Enum.join(doc ++ ["  five", ~s(  """), "", "  def run, do: :ok", "end\n"], "\n")
    )

    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "thing"])

    File.write!(
      Path.join(checkout, "thing.ex"),
      Enum.join(doc ++ ["  FIVE", ~s(  """), "", "  def run, do: :ok", "end\n"], "\n")
    )

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)
    rows = files |> Enum.find(&(&1.path == "thing.ex")) |> Map.fetch!(:rows)

    assert [_header, %{text: "  two", html: tail} | _rest] = rows
    assert %{html: code} = Enum.find(rows, &(&1[:text] == "  def run, do: :ok"))
    assert tail =~ "l-comment"
    assert code =~ "l-keyword-function"
    refute code =~ "l-comment"
  end

  test "a hunk that ends inside a heredoc leaves the next hunk of the file colored as code", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    doc = [~s(  @doc """), "  a", "  b", "  c", "  d", "  e", "  f", "  g", ~s(  """), "  def second, do: 2", ""]
    tail = ["  def third, do: 3", ""]
    was = ["defmodule Thing do", "  def first, do: 1"] ++ doc ++ tail ++ ["  def fourth, do: 4", "end\n"]
    File.write!(Path.join(checkout, "thing.ex"), Enum.join(was, "\n"))
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "thing"])
    is = ["defmodule Thing do", "  def first, do: :one"] ++ doc ++ tail ++ ["  def fourth, do: :four", "end\n"]
    File.write!(Path.join(checkout, "thing.ex"), Enum.join(is, "\n"))

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)
    rows = files |> Enum.find(&(&1.path == "thing.ex")) |> Map.fetch!(:rows)

    assert [%{kind: :hunk_header}, %{kind: :hunk_header}] = Enum.filter(rows, &(&1.kind == :hunk_header))

    for text <- ["  def third, do: 3", "  def fourth, do: :four"] do
      assert %{html: html} = Enum.find(rows, &(&1[:text] == text))
      assert html =~ "l-keyword-function"
      refute html =~ "l-comment"
    end
  end

  # The old side is the file at the diff's base, read at its old name, and the
  # base is the merge base rather than HEAD once a newer main is merged in.
  test "a deleted line is colored against the file as it was and an added one against the file as it is", %{
    scope: scope,
    project: project,
    task: task,
    checkout: checkout,
    remote: remote
  } do
    doc = [~s(  @moduledoc """), "  one", "  two", "  three", "  four"]

    File.write!(
      Path.join(remote, "was.ex"),
      Enum.join(["defmodule Was do"] ++ doc ++ ["  def was, do: 1", ~s(  """), "end\n"], "\n")
    )

    File.write!(
      Path.join(remote, "is.ex"),
      Enum.join(["defmodule Is do"] ++ doc ++ [~s(  """), "  def was, do: 1", "end\n"], "\n")
    )

    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "upstream change"])
    :ok = Git.fetch_default_branch(project, task)
    # The sandbox's checkout fetches what its repository fetched, as `git fetch` there would.
    git!(checkout, ["fetch", "--quiet", "origin"])
    git!(checkout, ["merge", "--no-edit", "origin/main"])
    git!(checkout, ["mv", "was.ex", "renamed.ex"])

    File.write!(
      Path.join(checkout, "renamed.ex"),
      Enum.join(["defmodule Was do"] ++ doc ++ [~s(  """), "  def is, do: 1", "end\n"], "\n")
    )

    File.write!(
      Path.join(checkout, "is.ex"),
      Enum.join(["defmodule Is do"] ++ doc ++ ["  def is, do: 1", ~s(  """), "end\n"], "\n")
    )

    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "the change"])

    assert {:ok, files} = Git.load_diff(scope, task, :branch)
    assert %{display_path: "was.ex → renamed.ex", rows: renamed} = Enum.find(files, &(&1.path == "renamed.ex"))
    assert %{rows: is} = Enum.find(files, &(&1.path == "is.ex"))

    assert %{html: inside_was} = Enum.find(renamed, &(&1[:line_kind] == :deleted))
    assert %{html: outside_is} = Enum.find(renamed, &(&1[:line_kind] == :added))
    assert %{html: outside_was} = Enum.find(is, &(&1[:line_kind] == :deleted))
    assert %{html: inside_is} = Enum.find(is, &(&1[:line_kind] == :added))
    assert inside_was =~ "l-comment"
    assert inside_is =~ "l-comment"
    assert outside_was =~ "l-keyword-function"
    assert outside_is =~ "l-keyword-function"
    refute outside_was =~ "l-comment"
    refute outside_is =~ "l-comment"
  end

  # Context rows take the new side's colors, so an old file read for them is thrown away.
  test "a file with nothing deleted never reads its old side", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "grown.ex"), "defmodule Grown do\n  def one, do: 1\nend\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "grown"])
    File.write!(Path.join(checkout, "grown.ex"), "defmodule Grown do\n  def one, do: 1\n  def two, do: 2\nend\n")
    head = String.trim(git!(checkout, ["rev-parse", "HEAD"]))
    test_pid = self()

    stub(Tools, :run, fn
      "git", ["cat-file", "blob", ^head <> ":" <> _path] = args, opts ->
        send(test_pid, :read_old_side)
        call_original(Tools, :run, ["git", args, opts])

      executable, args, opts ->
        call_original(Tools, :run, [executable, args, opts])
    end)

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)

    assert %{rows: rows} = Enum.find(files, &(&1.path == "grown.ex"))
    assert %{html: added} = Enum.find(rows, &(&1[:line_kind] == :added))
    assert %{html: context} = Enum.find(rows, &(&1[:line_kind] == :context))
    assert added =~ "l-keyword-function"
    assert context =~ "l-keyword"
    refute_received :read_old_side
  end

  test "a file whose hunks touch nothing that spans lines is colored as its hunk lines are", %{
    scope: scope,
    project: project,
    task: task,
    checkout: checkout,
    remote: remote
  } do
    was = Enum.map(1..20, &"  def f#{&1}, do: #{&1}")
    File.write!(Path.join(remote, "plain.ex"), Enum.join(["defmodule Plain do" | was], "\n") <> "\nend\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "upstream change"])
    :ok = Git.fetch_default_branch(project, task)
    # The sandbox's checkout fetches what its repository fetched, as `git fetch` there would.
    git!(checkout, ["fetch", "--quiet", "origin"])
    git!(checkout, ["merge", "--no-edit", "origin/main"])
    committed = List.replace_at(was, 5, "  def f6, do: :six")
    File.write!(Path.join(checkout, "plain.ex"), Enum.join(["defmodule Plain do" | committed], "\n") <> "\nend\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "six"])
    uncommitted = List.replace_at(committed, 14, "  def f15, do: :fifteen")
    File.write!(Path.join(checkout, "plain.ex"), Enum.join(["defmodule Plain do" | uncommitted], "\n") <> "\nend\n")

    for filter <- [:branch, :uncommitted] do
      assert {:ok, files} = Git.load_diff(scope, task, filter)
      lines = files |> Enum.find(&(&1.path == "plain.ex")) |> Map.fetch!(:rows) |> Enum.filter(&(&1.kind == :line))
      new = Enum.reject(lines, &(&1.line_kind == :deleted))
      old = Enum.reject(lines, &(&1.line_kind == :added))

      assert Enum.map(new, & &1.html) == new |> Enum.map(& &1.text) |> highlight_lines("plain.ex")

      assert old |> Enum.filter(&(&1.line_kind == :deleted)) |> Enum.map(& &1.html) ==
               old
               |> Enum.map(& &1.text)
               |> highlight_lines("plain.ex")
               |> Enum.zip(old)
               |> Enum.filter(fn {_html, row} -> row.line_kind == :deleted end)
               |> Enum.map(fn {html, _row} -> html end)
    end
  end

  # A file the highlighter cannot take whole is colored from its hunk lines, as
  # though nothing else were in it.
  test "a file that is not text outside its hunks still comes back colored", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    body = Enum.map_join(1..12, "", &"  def f#{&1}, do: #{&1}\n")
    File.write!(Path.join(checkout, "latin.ex"), <<"# caf", 0xE9, "\ndefmodule Latin do\n", body::binary, "end\n">>)
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "latin-1"])

    File.write!(
      Path.join(checkout, "latin.ex"),
      <<"# caf", 0xE9, "\ndefmodule Latin do\n", body::binary, "  def f13, do: 13\nend\n">>
    )

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)

    assert %{binary?: false, rows: rows} = Enum.find(files, &(&1.path == "latin.ex"))
    assert %{text: "  def f13, do: 13", html: html} = Enum.find(rows, &(&1[:line_kind] == :added))
    assert html =~ "l-keyword-function"
  end

  # A symlink's diff is the path it points at, which is not what reading it gives.
  test "a file that does not read as the diff shows it is colored from the diff's own lines", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    File.write!(Path.join(checkout, "linked.ex"), "defmodule Linked do\nend\n")
    File.write!(Path.join(checkout, "dangling.ex"), "defmodule Dangling do\nend\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "links"])
    File.rm!(Path.join(checkout, "linked.ex"))
    File.ln_s!("shipped.ex", Path.join(checkout, "linked.ex"))
    File.rm!(Path.join(checkout, "dangling.ex"))
    File.ln_s!("nowhere.ex", Path.join(checkout, "dangling.ex"))

    assert {:ok, files} = Git.load_diff(scope, task, :uncommitted)
    added = files |> Enum.flat_map(& &1.rows) |> Enum.filter(&(&1[:line_kind] == :added))

    assert [%{text: "nowhere.ex", html: nowhere}, %{text: "shipped.ex", html: shipped}] = Enum.sort_by(added, & &1.text)
    assert nowhere =~ "nowhere"
    assert shipped =~ "shipped"
  end

  test "a file in a language nothing here highlights comes back as its plain text", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    File.write!(Path.join(checkout, "notes.txt"), "just prose\n")

    assert {:ok, files} = Git.load_diff(scope, task, :branch)
    rows = files |> Enum.find(&(&1.path == "notes.txt")) |> Map.fetch!(:rows)

    assert %{text: "just prose", html: nil} = Enum.find(rows, &(&1[:line_kind] == :added))
  end

  test "an untracked file is in the diff, added whole", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "brand_new.ex"), "one\ntwo\n")

    assert {:ok, files} = Git.load_diff(scope, task, :branch)
    new_file = Enum.find(files, &(&1.path == "brand_new.ex"))

    assert new_file.status == :added
    assert [%{kind: :hunk_header, text: "@@ -0,0 +1,2 @@"}, %{text: "one"}, %{text: "two"}] = new_file.rows
  end

  test "an untracked binary file is named rather than drawn", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "logo.png"), <<137, 80, 78, 71, 0, 1, 2>>)

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert %{binary?: true, rows: [%{kind: :binary}]} = Enum.find(files, &(&1.path == "logo.png"))
  end

  # Bytes that are not text cannot be sent to the browser as lines, so a file
  # with no NUL in it is still binary when it is not valid UTF-8.
  test "an untracked file that is not text is named rather than drawn", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "blob.bin"), <<0x82, 0xFF, 0x41, ?\n>>)

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert %{binary?: true, status: :added, rows: [%{kind: :binary}]} = Enum.find(files, &(&1.path == "blob.bin"))
  end

  # git prints a text file's bytes as they are, and bytes that are not UTF-8
  # cannot be sent to the browser as lines.
  test "a committed file that is not text is named rather than drawn", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "menu.csv"), <<"caf", 0xE9, "\n">>)
    git!(checkout, ["add", "menu.csv"])
    git!(checkout, ["commit", "-m", "latin-1"])

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert %{binary?: true, status: :added, additions: 0, deletions: 0, rows: [%{kind: :binary}]} =
             Enum.find(files, &(&1.path == "menu.csv"))
  end

  test "an empty untracked file is added with no lines in it", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "empty.ex"), "")

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert %{status: :added, rows: []} = Enum.find(files, &(&1.path == "empty.ex"))
  end

  test "a new file under .rail is part of the diff, like any other", %{scope: scope, task: task, checkout: checkout} do
    File.mkdir_p!(Path.join(checkout, ".rail"))
    File.write!(Path.join(checkout, ".rail/notes.md"), "notes\n")

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert Enum.any?(files, &(&1.path == ".rail/notes.md"))
  end

  # Nothing has forked from the base yet, so there is no merge base to diff from.
  test "a branch with no merge base falls back to what is uncommitted", %{scope: scope, task: task, checkout: checkout} do
    git!(checkout, ["checkout", "--quiet", "--orphan", "unrelated"])
    git!(checkout, ["commit", "--quiet", "-m", "unrelated"])
    git!(checkout, ["checkout", "--quiet", "-B", task.branch_name])
    File.write!(Path.join(checkout, "tracked.txt"), "changed\n")

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert Enum.any?(files, &(&1.path == "wip.ex"))
  end

  test "a repository without the task's branch has no diff to read", %{scope: scope, task: task} do
    git!(Task.repo_path(task), ["update-ref", "-d", "refs/heads/#{task.branch_name}"])
    File.rm_rf!(task.checkout_path)

    assert {:error, :no_checkout} = Git.load_diff(scope, task)
  end

  test "an untracked file that cannot be read contributes nothing", %{scope: scope, task: task, checkout: checkout} do
    File.write!(Path.join(checkout, "locked.ex"), "secret\n")
    File.chmod!(Path.join(checkout, "locked.ex"), 0o000)

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    refute Enum.any?(files, &(&1.path == "locked.ex"))
  end

  # A link is drawn by where it points, as git draws a tracked one, so one an agent
  # aims outside the worktree never shows what it reaches.
  test "an untracked link is drawn as its target, never what the target holds", %{
    scope: scope,
    task: task,
    checkout: checkout
  } do
    outside = checkout <> "_outside.txt"
    File.write!(outside, "secret\n")
    on_exit(fn -> File.rm(outside) end)
    File.ln_s!(outside, Path.join(checkout, "notes.txt"))
    File.ln_s!("nowhere", Path.join(checkout, "dangling.ex"))

    assert {:ok, files} = Git.load_diff(scope, task, :branch)

    assert %{status: :added, rows: [%{kind: :hunk_header}, %{line_kind: :added, text: ^outside}]} =
             Enum.find(files, &(&1.path == "notes.txt"))

    assert %{rows: [%{kind: :hunk_header}, %{line_kind: :added, text: "nowhere"}]} =
             Enum.find(files, &(&1.path == "dangling.ex"))
  end

  test "a task whose worktree is gone has no diff to read", %{scope: scope, task: task} do
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: "/tmp/gone_#{System.unique_integer([:positive])}"})

    assert {:error, :no_checkout} = Git.load_diff(scope, task)
  end

  test "a file that has not moved keeps the rows it was drawn with", %{scope: scope, task: task} do
    {:ok, files} = Git.load_diff(scope, task, :branch)
    shipped = Enum.find(files, &(&1.path == "shipped.ex"))
    {:ok, _marked} = Git.set_file_viewed(scope, task, :diff, shipped.path, shipped.digest, true)

    kept =
      Enum.map(files, fn file ->
        %{file | viewed?: false, rows: Enum.map(file.rows, &Map.put(&1, :html, "kept"))}
      end)

    assert {:ok, files} = Git.load_diff(scope, task, :branch, kept)

    assert %{viewed?: true, rows: [_header, %{html: "kept"}]} = Enum.find(files, &(&1.path == "shipped.ex"))
  end

  test "a file that moved is read and highlighted afresh", %{scope: scope, task: task, checkout: checkout} do
    {:ok, files} = Git.load_diff(scope, task, :branch)
    kept = Enum.map(files, fn file -> %{file | rows: Enum.map(file.rows, &Map.put(&1, :html, "kept"))} end)

    File.write!(Path.join(checkout, "wip.ex"), "rewritten\n")

    assert {:ok, files} = Git.load_diff(scope, task, :branch, kept)

    assert %{rows: [_header, %{text: "rewritten", html: html}]} = Enum.find(files, &(&1.path == "wip.ex"))
    assert html =~ "rewritten"
  end

  test "a file is read only while it still looks the way it did", %{scope: scope, task: task} do
    {:ok, files} = Git.load_diff(scope, task, :branch)
    shipped = Enum.find(files, &(&1.path == "shipped.ex"))
    refute shipped.viewed?

    {:ok, _marked} = Git.set_file_viewed(scope, task, :diff, shipped.path, shipped.digest, true)

    {:ok, files} = Git.load_diff(scope, task, :branch)
    assert Enum.find(files, &(&1.path == "shipped.ex")).viewed?

    {:ok, _moved} = Git.set_file_viewed(scope, task, :diff, shipped.path, "a_stale_digest", true)

    {:ok, files} = Git.load_diff(scope, task, :branch)
    refute Enum.find(files, &(&1.path == "shipped.ex")).viewed?
  end
end
