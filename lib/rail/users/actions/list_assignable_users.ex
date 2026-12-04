defmodule Rail.Users.Actions.ListAssignableUsers do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Users.Schemas.User

  @issue_roles ["tester", "dev"]

  @doc """
  Lists the users an issue can be assigned to: those who connected GitHub, have a role that opens Issues and were not removed.
  `:project_id` keeps the admins and the users granted that project.
  """
  def list_assignable_users(opts \\ []) do
    User
    |> where([u], not is_nil(u.github_id) and is_nil(u.removed_at))
    |> where([u], fragment("? && ?::text[]", u.roles, ^@issue_roles))
    |> then(&if(id = opts[:project_id], do: where(&1, [u], u.admin or ^id in u.project_ids), else: &1))
    |> order_by([u], asc: u.name, asc: u.login)
    |> Repo.all()
  end
end
