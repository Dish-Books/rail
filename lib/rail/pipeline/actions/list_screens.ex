defmodule Rail.Pipeline.Actions.ListScreens do
  @moduledoc """
  Reads the screen states the latest round shot or carried forward, each by its latest shot.
  """

  import Ecto.Query

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `task`'s `%Screen{}` states of the newest round that has any, by label, the key breaking a tie, so a round's
  retakes never reorder them. `file` is relative to the QA folder, and `findings` are `%{key:, title:}` whose evidence
  cites that picture. `all_rounds: true` lists earlier rounds' states too, and `platform:` iOS's or Android's, kept in
  the platform's own folder, whose `file` starts with it.
  """
  def list_screens(%Task{id: task_id} = task, opts \\ []) do
    platform = if opts[:platform] in [:ios, :android], do: opts[:platform], else: :web

    screens =
      Repo.all(
        from(s in Screen,
          where: s.task_id == ^task_id and s.platform == ^platform,
          order_by: [asc: s.label, asc: s.key]
        )
      )

    case screens do
      [] -> []
      screens -> screens |> with_findings(Pipeline.list_findings(task)) |> latest_round(opts[:all_rounds])
    end
  end

  defp with_findings(screens, findings) do
    Enum.map(screens, fn %Screen{file: file} = screen ->
      file = Path.basename(file)
      %{screen | findings: for(finding <- findings, cites?(finding, file), do: %{key: finding.key, title: finding.title})}
    end)
  end

  defp latest_round(screens, true), do: screens

  defp latest_round(screens, _latest_only) do
    newest = screens |> Enum.map(& &1.round) |> Enum.max()
    Enum.filter(screens, &(&1.round == newest))
  end

  defp cites?(%Finding{evidence: evidence}, file) do
    names = for %{path: path} when is_binary(path) <- evidence, do: Path.basename(path)

    Enum.any?(names, &(&1 == file or String.ends_with?(&1, "-" <> file)))
  end
end
