defmodule Rail.Issues.Actions.ClaimIssue do
  @moduledoc """
  Assigns an unassigned issue to the scope's user, who must have connected GitHub.
  """

  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Users.Schemas.User

  @doc """
  Makes the scope's user the owner of `issue`, unless somebody already is, or says why they cannot own it:
  `{:error, :github_not_linked}` for someone without GitHub.
  """
  def claim_issue(%Scope{user: %User{id: user_id}}, %Issue{} = issue) do
    case Repo.get(User, user_id) || {:error, :not_found} do
      %User{github_id: github_id} = user when is_binary(github_id) -> claim(user, issue)
      %User{} -> {:error, :github_not_linked}
      {:error, reason} -> {:error, reason}
    end
  end

  defp claim(user, %Issue{} = issue) do
    case Repo.get_by!(Issue, id: issue.id, project_id: issue.project_id) do
      %Issue{owner_user_id: owner_user_id} when is_binary(owner_user_id) ->
        {:error, :already_assigned}

      %Issue{} = unassigned ->
        claimed = unassigned |> Issue.changeset(%{owner_user_id: user.id}) |> Repo.update!()
        {:ok, claimed}
    end
  end
end
