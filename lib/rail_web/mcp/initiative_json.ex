defmodule RailWeb.Mcp.InitiativeJSON do
  @moduledoc false

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Initiatives.Schemas.InitiativeComment
  alias Rail.Issues.Schemas.Issue
  alias Rail.Users.Schemas.User

  # get_initiative answers with the newest few updates; the initiative's page keeps them all.
  @updates 3

  @doc "Each initiative's progress and expected date; its projects must be loaded."
  def index(%{initiatives: initiatives, today: today}), do: %{initiatives: Enum.map(initiatives, &data(&1, today))}

  @doc """
  The initiative in full: its projects, its tickets with their owners, and its updates with their authors must be loaded.
  """
  def show(%{initiative: %Initiative{} = initiative, today: today}) do
    full =
      initiative
      |> data(today)
      |> Map.merge(%{
        notes: initiative.notes,
        tickets: Enum.map(initiative.issues, &ticket/1),
        updates: initiative.comments |> Enum.take(@updates) |> Enum.map(&update/1)
      })

    %{initiative: full}
  end

  defp data(initiative, today) do
    %{
      name: initiative.name,
      projects: Enum.map(initiative.projects, & &1.key),
      percent_done: Initiative.calculate_percent(initiative),
      done: initiative.done_count,
      total: initiative.ticket_count,
      expected_on: initiative.expected_on,
      due: Initiative.calculate_due_text(initiative, today),
      url: RailWeb.Endpoint.url() <> "/initiatives/" <> initiative.id
    }
  end

  defp ticket(%Issue{} = issue) do
    %{
      identifier: issue.identifier,
      title: issue.title,
      status: Issue.calculate_status_name(issue),
      assignee: login(issue.owner_user)
    }
  end

  defp update(%InitiativeComment{} = comment),
    do: %{author: login(comment.author_user), body: comment.body, posted_at: comment.inserted_at}

  defp login(%User{login: login}), do: login
  defp login(nil), do: nil
end
