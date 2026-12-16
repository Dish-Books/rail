defmodule Rail.Git.Actions.LoadBranchHistory do
  @moduledoc """
  The branch's own commits along its first parent, newest first, each labeled by what made it: a merge
  of the default branch or of what was pushed to the branch itself, the engineer's work before Review's first
  round read it, or the fix round whose commits came after that round's read. Each carries its stat against its first parent, so a merge's is
  what main brought in, and a merge the conflicts git met in it.
  """

  use Nebulex.Caching, cache: Rail.Cache

  import Rail.Git.Utils.WorkTree

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @field <<31>>
  @record <<30>>

  @doc """
  Returns `task`'s branch as `%{base:, head:, files:, additions:, deletions:, commits:}`: the default
  branch's name, the branch head's short sha, and what the branch changed in all since it forked. `rounds` are the
  commits Review's rounds read, in order, which label what came between them. Each commit is `%{sha:,
  short_sha:, parent:, subject:, at:, label:, merge?:, main?:, merged:, conflicts:, files:, additions:,
  deletions:}`, with `merged` the commit a merge brought in and `main?` whether that is the default branch's.
  A branch git cannot read has no commits and no head.
  """
  def load_branch_history(%Task{} = task, rounds) do
    %Project{default_branch: base} = Repo.get!(Project, task.project_id)

    with %{repo: repo, head: head_sha} <- work_tree(task),
         {base_sha, 0} <- Tools.run("git", ["rev-parse", "--verify", "--quiet", "origin/#{base}^{commit}"], cd: repo) do
      read_history(task, repo, base, head_sha, String.trim(base_sha), rounds)
    else
      _unreadable -> unreadable(base)
    end
  end

  @doc false
  @decorate cacheable(
              key: {:branch_history, task.id, task.branch_name, head_sha, base, base_sha, rounds},
              match: &read?/1,
              opts: [ttl: to_timeout(hour: 1)]
            )
  def read_history(%Task{} = task, repo, base, head_sha, base_sha, rounds) do
    format = @record <> Enum.join(["%H", "%h", "%p", "%s", "%cI"], @field) <> @field

    args = [
      "log",
      "--first-parent",
      "--diff-merges=first-parent",
      "--numstat",
      "--format=#{format}",
      "#{base_sha}..#{head_sha}"
    ]

    with {log, 0} <- Tools.run("git", args, cd: repo, stderr_to_stdout: true),
         {stat, 0} <- Tools.run("git", ["diff", "--numstat", "#{base_sha}...#{head_sha}"], cd: repo),
         {head, 0} <- Tools.run("git", ["rev-parse", "--short", head_sha], cd: repo, stderr_to_stdout: true) do
      branch = %{repo: repo, base_sha: base_sha, name: task.branch_name}
      read = Enum.map(rounds, &read_by(repo, base_sha, &1))
      commits = log |> String.split(@record, trim: true) |> Enum.flat_map(&commit(&1, branch, read))

      Map.merge(%{base: base, head: String.trim(head), commits: commits}, numstat(stat))
    else
      # coveralls-ignore-next-line (both ends were just resolved, so only a broken repository fails here)
      _unreadable -> unreadable(base)
    end
  end

  defp read?(%{head: head}), do: is_binary(head)

  defp unreadable(base), do: %{base: base, head: nil, commits: [], files: 0, additions: 0, deletions: 0}

  defp read_by(repo, base_sha, head) do
    case Tools.run("git", ["rev-list", "#{base_sha}..#{head}"], cd: repo, stderr_to_stdout: true) do
      {shas, 0} -> MapSet.new(String.split(shas))
      _gone -> MapSet.new()
    end
  end

  defp commit(record, %{repo: repo} = branch, read) do
    case String.split(record, @field) do
      [sha, short_sha, parents, subject, at, stat] ->
        {:ok, at, _offset} = DateTime.from_iso8601(at)
        parents = String.split(parents)
        main? = main?(branch, parents)

        [
          Map.merge(
            %{
              sha: sha,
              short_sha: short_sha,
              parent: List.first(parents),
              subject: subject,
              at: at,
              label: label(sha, parents, main?, branch, read),
              merge?: length(parents) > 1,
              main?: main?,
              merged: Enum.at(parents, 1),
              conflicts: conflicts(repo, parents)
            },
            numstat(stat)
          )
        ]

      _malformed ->
        []
    end
  end

  defp main?(%{repo: repo, base_sha: base_sha}, [_first, second | _more]) do
    match?(
      {_output, 0},
      Tools.run("git", ["merge-base", "--is-ancestor", second, base_sha],
        cd: repo,
        stderr_to_stdout: true
      )
    )
  end

  defp main?(_branch, _parents), do: false

  defp label(_sha, [_first, _second | _more], true, _branch, _read), do: "Merge main"
  defp label(_sha, [_first, _second | _more], false, %{name: name}, _read), do: "Merge origin/#{name}"

  defp label(sha, _parents, _main?, _branch, read),
    do: read |> Enum.find_index(&MapSet.member?(&1, sha)) |> round_label(length(read))

  defp round_label(0, _rounds), do: "Implement"
  defp round_label(nil, 0), do: "Implement"
  defp round_label(nil, rounds), do: "Fix round #{rounds}"
  defp round_label(round, _rounds), do: "Fix round #{round}"

  defp conflicts(repo, [first, second]) do
    case Tools.run("git", ["merge-tree", "--write-tree", "--name-only", "--no-messages", first, second],
           cd: repo,
           stderr_to_stdout: true
         ) do
      {output, 1} -> output |> String.split("\n", trim: true) |> length() |> Kernel.-(1)
      _clean -> 0
    end
  end

  defp conflicts(_repo, _parents), do: 0

  defp numstat(stat) do
    rows =
      for line <- String.split(stat, "\n", trim: true),
          [added, deleted, _path] <- [String.split(line, "\t", parts: 3)],
          do: {added, deleted}

    %{
      files: length(rows),
      additions: Enum.sum_by(rows, &count(elem(&1, 0))),
      deletions: Enum.sum_by(rows, &count(elem(&1, 1)))
    }
  end

  defp count(number) do
    case Integer.parse(number) do
      {count, ""} -> count
      _binary -> 0
    end
  end
end
