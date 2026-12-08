defmodule Rail.Issues.Actions.CreateIssue do
  @moduledoc """
  Opens a ticket.

  Postgres names an
  issue (`identifier`, `branch_name`, the URL), and the pipeline uses those the
  moment the row exists: the branch a task's checkout is on and the scratch file a
  product run writes its ticket into are both named after them. An issue that had
  to wait for them would be an issue nothing could act on yet.
  """

  import Rail.Issues.Utils.NextIssueNumber

  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Tracker
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope

  @origins List.delete(Issue.origins(), :preexisting)
  @opened_by_rail [:workflow, :curator]
  @draws 5

  @doc """
  Creates the ticket and inserts the issue it came back as.

  A blank title or an estimate below 0 is the changeset's error.

  `attrs` carries `:title`, `:description` and `:origin`, how the ticket was opened, and optionally `:origin_issue_id`,
  the ticket a Review finding or Testing follow-up came from, `:id`, drawn by a caller that stored files under it first,
  `:priority`, `:estimate`,
  `:owner_user_id`, `:workflow_id`, the workflow opening it, `:skipped_steps`, the steps its file
  turned off, `:stages`, the `IssueStage`s its file named, `:parent`, the issue it is a sub-issue of, and `:cycle_id`,
  the cycle the ticket opens in, and `:initiative_id`, the initiative it joins, both of which the caller has already
  checked, and `:support_conversation_id`, the support conversation it was created from. The ticket is opened in Todo,
  the scope's user its creator unless Rail opened it. Broadcasts `{:issue_created, issue_id}` on `"issues"`.

  The issue is filed under the project's next number, drawn again when another issue took it first, up to #{@draws}
  times.
  """
  def create_issue(%Scope{} = scope, %Project{} = project, %{origin: origin} = attrs) when origin in @origins do
    case Issue.edit_changeset(%Issue{}, Map.take(attrs, [:title, :estimate])) do
      %Ecto.Changeset{valid?: true} ->
        {:ok, tracked} = Tracker.create_issue(scope, project, Map.put(attrs, :state, :todo))

        local =
          Map.merge(tracked, %{
            project_id: project.id,
            owner_user_id: attrs[:owner_user_id],
            priority: attrs[:priority] || :medium,
            estimate: attrs[:estimate],
            workflow_id: attrs[:workflow_id]
          })

        %Issue{
          skipped_steps: attrs[:skipped_steps] || [],
          stages: attrs[:stages] || [],
          cycle_id: tracked[:cycle_id],
          parent_id: tracked[:parent_id],
          initiative_id: attrs[:initiative_id],
          support_conversation_id: attrs[:support_conversation_id],
          origin: origin,
          origin_issue_id: attrs[:origin_issue_id],
          created_by_user_id: if(origin in @opened_by_rail, do: nil, else: scope.user && scope.user.id)
        }
        |> Issue.changeset(local)
        |> Ecto.Changeset.put_change(:id, tracked[:id])
        |> insert_numbered(project, @draws)
        |> case do
          {:ok, %Issue{} = issue} ->
            Phoenix.PubSub.broadcast(Rail.PubSub, "issues", {:issue_created, issue.id})
            {:ok, %{issue | project: project}}

          {:error, changeset} ->
            {:error, changeset}
        end

      %Ecto.Changeset{} = changeset ->
        {:error, changeset}
    end
  end

  defp insert_numbered(changeset, project, draws) do
    mode = if Repo.in_transaction?(), do: :savepoint, else: :transaction

    changeset
    |> Ecto.Changeset.put_change(:number, next_issue_number(project))
    |> Repo.insert(returning: true, mode: mode)
    |> case do
      {:error, %Ecto.Changeset{errors: [number: _taken]}} when draws > 1 -> insert_numbered(changeset, project, draws - 1)
      inserted -> inserted
    end
  end
end
