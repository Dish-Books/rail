defmodule Rail.Pipeline.Actions.SaveFinding do
  @moduledoc """
  Saves what the Review lead says about one finding. A new key is raised in the current round against HEAD's
  commit and checked whole; a known key only gets a dated note in the round it is said in, and its status,
  so nothing it said when raised is ever rewritten. A Fix finding a pass finds still failing is carried into
  that round with its ruling, and one ruled Don't fix or New issue is not argued again. A fixed finding saved open again, as a
  later decision can reopen one, loses its ruling, so the human rules it afresh. A Fix finding saved fixed is the
  fix round's report on it, refused until it names every place covered or left, the test that failed first
  and the files it changed. A finding saved fixed names HEAD's commit as the one it was fixed in.
  """

  import Ecto.Changeset
  import Rail.Pipeline.Utils.QaEvidenceKind
  import Rail.Pipeline.Utils.ReadTextHead

  alias Rail.Git
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.FindingPlace
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage
  alias Rail.Tools

  @text_limit 16_384

  @doc """
  Saves the finding in `attrs` on `task`. Returns `{:ok, finding}` as the row now stands, `{:error, changeset}`
  naming what was refused, or `{:error, {:review_finished, stage}}` for a new key once the task is past Review.
  """
  def save_finding(%Task{} = task, attrs) when is_map(attrs) do
    task = Repo.preload(task, :issue)
    attrs = stringify(attrs)
    head = head(task)
    said = %{round: round(Pipeline.read_review(task), head), at: DateTime.utc_now(), commit: head}

    result =
      case is_binary(attrs["key"]) && Repo.get_by(Finding, task_id: task.id, key: attrs["key"]) do
        %Finding{decision: :skip} = finding ->
          {:error, finding |> change() |> add_error(:key, "was ruled Don't fix by the human, so leave it be")}

        %Finding{decision: :new_issue} = finding ->
          {:error,
           finding
           |> change()
           |> add_error(:key, "was ruled New issue by the human, a follow-up outside this task, so leave it be")}

        %Finding{} = finding ->
          if Finding.outstanding?(finding) and to_string(attrs["status"]) == "fixed",
            do: fix(task, finding, attrs, said),
            else: note(task, finding, attrs, said)

        _new ->
          raise_finding(task, attrs, said)
      end

    with {:ok, finding} <- result do
      Pipeline.broadcast_output_saved(task)
      {:ok, finding}
    end
  end

  defp raise_finding(%Task{stage: stage}, _attrs, _said) when stage in [:finalize, :merged],
    do: {:error, {:review_finished, stage}}

  defp raise_finding(%Task{} = task, attrs, said) do
    build = fn evidence ->
      %Finding{task_id: task.id, round: said.round, raised_in: said.commit}
      |> Finding.raise_changeset(Map.put(attrs, "evidence", evidence))
      |> change(link(task, attrs["checklist_rule"]))
      |> Finding.note_changeset(%{note: Map.merge(said, %{kind: :raised, text: attrs["note"]})})
    end

    with {:ok, changeset} <- attach_then(build, task, attrs["key"], attrs["evidence"], said) do
      Repo.insert(changeset)
    end
  end

  defp note(%Task{} = task, %Finding{} = finding, attrs, said) do
    status = attrs["status"] || finding.status

    build = fn evidence ->
      changeset =
        Finding.note_changeset(finding, %{
          status: status,
          evidence: evidence,
          note: Map.merge(said, %{kind: :pass, status: status, text: attrs["note"]})
        })

      fixed_in =
        cond do
          finding.status == :fixed and get_field(changeset, :status) == :fixed -> finding.fixed_in
          get_field(changeset, :status) == :fixed -> said.commit
          true -> nil
        end

      changeset = put_change(changeset, :fixed_in, fixed_in)

      changeset =
        if finding.status == :fixed and get_field(changeset, :status) == :open,
          do: change(changeset, decision: nil, decided_by_id: nil),
          else: changeset

      carried? =
        finding.decision == :fix and get_field(changeset, :status) == :not_fixed and finding.carried_round != said.round

      if carried?,
        do: Finding.note_changeset(changeset, %{carried_round: said.round, note: Map.put(said, :kind, :carried)}),
        else: changeset
    end

    with {:ok, changeset} <- attach_then(build, task, finding.key, attrs["evidence"], said) do
      Repo.update(changeset)
    end
  end

  defp fix(%Task{} = task, %Finding{places: places} = finding, attrs, said) do
    numbers = 1..max(length(places), 1)//1
    covered = for n <- entries(attrs["covered"]), is_integer(n), n in numbers, uniq: true, do: n

    left =
      for %{"place" => n, "reason" => reason} <- entries(attrs["left"]),
          is_integer(n) and is_binary(reason),
          do: {n, reason}

    files =
      for file <- entries(attrs["files"]), is_binary(file), String.trim(file) != "", uniq: true, do: String.trim(file)

    unaccounted = Enum.reject(numbers, &(&1 in covered or List.keymember?(left, &1, 0)))

    cond do
      places != [] and covered == [] ->
        refuse(finding, :covered, "is the numbers of the places, from 1, the fix covers")

      not test?(attrs["test"]) ->
        refuse(finding, :test, "is the `file` and `name` of the test that failed before the fix")

      Enum.any?(left, fn {_n, reason} -> String.trim(reason) == "" end) ->
        refuse(finding, :left, "needs the reason the fix leaves each place it lists")

      places != [] and unaccounted != [] ->
        refuse(
          finding,
          :covered,
          "leaves place #{Enum.join(unaccounted, ", ")} unaccounted for: cover it, or list it in `left` with the reason the fix leaves it"
        )

      true ->
        save_fix(task, finding, %{covered: covered, left: left, files: files, test: attrs["test"]}, attrs, said)
    end
  end

  defp save_fix(%Task{} = task, %Finding{} = finding, fix, attrs, said) do
    places =
      finding.places
      |> Enum.with_index(1)
      |> Enum.map(fn {place, n} ->
        case List.keyfind(fix.left, n, 0) do
          {^n, reason} -> FindingPlace.leave_changeset(place, reason)
          nil -> FindingPlace.leave_changeset(place, nil)
        end
      end)

    note = %{
      round: max(length(Pipeline.read_review(task)), 1),
      kind: :fix,
      at: said.at,
      commit: said.commit,
      text: attrs["note"],
      covered:
        for(
          n <- fix.covered,
          %FindingPlace{} = place <- [Enum.at(finding.places, n - 1)],
          do: FindingPlace.describe(place)
        ),
      left:
        for(
          {n, reason} <- fix.left,
          %FindingPlace{} = place <- [Enum.at(finding.places, n - 1)],
          do: "#{FindingPlace.describe(place)}: #{String.trim(reason)}"
        ),
      files: fix.files,
      test: "#{String.trim(fix.test["file"])}: #{String.trim(fix.test["name"])}"
    }

    build = fn evidence ->
      finding
      |> Finding.note_changeset(%{status: :fixed, fixed_in: said.commit, evidence: evidence, note: note})
      |> put_embed(:places, places)
    end

    with {:ok, changeset} <- attach_then(build, task, finding.key, attrs["evidence"], said) do
      Repo.update(changeset)
    end
  end

  defp test?(%{"file" => file, "name" => name}) when is_binary(file) and is_binary(name),
    do: String.trim(file) != "" and String.trim(name) != ""

  defp test?(_none), do: false

  defp entries(entries) when is_list(entries), do: entries
  defp entries(_none), do: []

  defp refuse(%Finding{} = finding, field, message), do: {:error, finding |> change() |> add_error(field, message)}

  defp attach_then(build, %Task{} = task, key, cited, said) do
    entries = if is_list(cited), do: cited, else: []

    with %Ecto.Changeset{valid?: true} <- build.(entries),
         {:ok, attached} <- attach_evidence(task, key, entries, said) do
      {:ok, build.(attached)}
    else
      %Ecto.Changeset{} = refused -> {:error, refused}
      {:error, text} -> {:error, add_error(build.(entries), :evidence, text)}
    end
  end

  defp link(%Task{project_id: project_id}, id) when is_binary(id) do
    case Learnings.list_learnings(ids: [id], project_id: project_id) do
      {:ok, [%Learning{kind: :calibration}]} -> %{rule_id: nil, suppressed_by_id: id}
      {:ok, [%Learning{}]} -> %{rule_id: id, suppressed_by_id: nil}
      {:ok, []} -> %{rule_id: nil, suppressed_by_id: nil}
    end
  end

  defp link(%Task{}, _no_rule), do: %{rule_id: nil, suppressed_by_id: nil}

  defp head(%Task{} = task) do
    if Task.checkout_present?(task), do: Git.branch_fingerprint(task)[:head_sha]
  end

  defp stringify(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp round(passes, head) do
    case List.last(passes) do
      %{head: ^head, finished_at: nil} when is_binary(head) -> length(passes)
      _new_head -> length(passes) + 1
    end
  end

  defp attach_evidence(%Task{scratch_path: scratch_path} = task, key, entries, %{commit: _commit, at: _at} = said)
       when is_list(entries) do
    qa = Path.join(scratch_path, "qa")
    found = Enum.map(entries, &find(task, qa, &1))

    case Enum.find(found, &match?({:error, _text}, &1)) do
      {:error, text} -> {:error, text}
      nil -> {:ok, Enum.map(found, &attach(task, key, &1, said))}
    end
  end

  defp find(%Task{} = task, qa, %{"path" => path} = entry) when is_binary(path) do
    with true <- FindingEvidence.confined?(path),
         {:ok, data} <- read(task, qa, path) do
      {:file, Map.drop(entry, ["commit", "taken_at"]), data}
    else
      _not_a_file -> {:error, "#{path} is not a file in #{qa}"}
    end
  end

  defp find(%Task{}, _qa, %{} = entry), do: {:said, Map.drop(entry, ["commit", "taken_at"])}

  defp read(%Task{} = task, _qa, "evidence/" <> _rest = path), do: object(FindingEvidence.object_key(task.id, path))

  defp read(%Task{} = task, qa, path) do
    case Tools.get_sandbox_file(task, Path.join(qa, path)) do
      {:ok, data} -> {:ok, data}
      {:error, _not_in_pod} -> object(Task.qa_picture_key(task, path))
    end
  end

  defp object(key) do
    with {:ok, _content_type, data} <- Storage.get_object(key), do: {:ok, data}
  end

  defp attach(%Task{} = task, key, {:file, entry, data}, said),
    do: Map.merge(copy(task, key, entry, data), %{"commit" => said.commit, "taken_at" => said.at})

  defp attach(%Task{}, _key, {:said, entry}, said),
    do: Map.merge(entry, %{"commit" => said.commit, "taken_at" => said.at})

  defp copy(%Task{id: task_id}, key, %{"path" => path} = entry, data) do
    folder = "evidence/#{key}/"

    if String.starts_with?(path, folder) do
      entry
    else
      attached = "#{folder}#{System.unique_integer([:positive])}-#{Path.basename(path)}"
      :ok = Storage.put_object(FindingEvidence.object_key(task_id, attached), MIME.from_path(attached), data)
      read_in(%{entry | "path" => attached}, data)
    end
  end

  defp read_in(%{"text" => text} = entry, _data) when is_binary(text), do: entry

  defp read_in(%{"path" => path} = entry, data) do
    with :text <- qa_evidence_kind(path, data),
         {:text, text, truncated} <- read_text_head(data, @text_limit),
         false <- Finding.markup?(text) do
      Map.put(entry, "text", if(truncated, do: text <> "\n[cut short here; open the file for the rest]", else: text))
    else
      _not_text -> entry
    end
  end
end
