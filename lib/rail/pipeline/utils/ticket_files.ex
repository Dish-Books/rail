defmodule Rail.Pipeline.Utils.TicketFiles do
  @moduledoc """
  The files a ticket and its comments link from Rail's bucket, which an agent cannot open by their links, kept in its
  task's `ticket-files` folder.
  """

  import Ecto.Query

  alias Rail.Issues
  alias Rail.Issues.Schemas.Comment
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @link ~r|https?://[^\s)\]"'<>]*/issues/(iss_[0-9a-z]+)/assets/([0-9a-f]{8}-[0-9a-f-]{27}-[\w.-]*\w)|
  @max_bytes 10 * 1_048_576

  @doc """
  The files `task`'s ticket and its comments link from Rail's bucket, as turn files at `ticket-files/<name>` that
  name their object, each read only up to 10 MB.
  """
  def ticket_files(%Task{} = task) do
    for %{issue_id: issue_id, name: name} <- linked_files(task),
        key = Issues.asset_key(%Issue{id: issue_id}, name),
        do: %{path: file_path(task, name), object: key, max_bytes: @max_bytes, mode: 0o644}
  end

  @doc """
  Where each file `task`'s ticket and comments link is kept for its agent, as a brief's paragraph, or `""` for none.
  """
  def format_ticket_files(%Task{} = task) do
    case linked_files(task) do
      [] ->
        ""

      files ->
        lines = Enum.map_join(files, "\n", &"- #{&1.url} is at #{file_path(task, &1.name)}")

        """

        The ticket and its comments link files kept in Rail, which their links do not open for you. Each is copied into your workspace before every turn, so read it there. One over 10 MB is not copied.

        #{lines}
        """
    end
  end

  defp linked_files(%Task{issue_id: issue_id, project_id: project_id}) do
    %Issue{description: description} = Repo.get!(Issue, issue_id)

    bodies =
      Repo.all(from c in Comment, where: c.issue_id == ^issue_id, order_by: [c.inserted_at, c.id], select: c.body)

    links =
      for text <- [description | bodies],
          is_binary(text),
          [url, linked_issue_id, name] <- Regex.scan(@link, text),
          uniq: true,
          do: %{url: url, issue_id: linked_issue_id, name: name}

    linked_issue_ids = links |> Enum.map(& &1.issue_id) |> Enum.uniq()

    in_project =
      MapSet.new(
        Repo.all(from i in Issue, where: i.id in ^linked_issue_ids and i.project_id == ^project_id, select: i.id)
      )

    links
    |> Enum.filter(&MapSet.member?(in_project, &1.issue_id))
    |> Enum.uniq_by(& &1.name)
  end

  defp file_path(%Task{scratch_path: scratch_path}, name), do: Path.join([scratch_path, "ticket-files", name])
end
