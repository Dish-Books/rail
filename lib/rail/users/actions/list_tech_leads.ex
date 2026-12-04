defmodule Rail.Users.Actions.ListTechLeads do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Users.Schemas.User

  @issue_roles ["tester", "dev"]

  @doc """
  Lists the tech leads with a role that opens Issues who can open the project with `project_id`, by name, so Finalize can say whom to ask.
  """
  def list_tech_leads(project_id) when is_binary(project_id) do
    User
    |> where(
      [u],
      u.tech_lead and is_nil(u.removed_at) and fragment("? && ?::text[]", u.roles, ^@issue_roles) and
        (u.admin or ^project_id in u.project_ids)
    )
    |> order_by([u], asc: u.name, asc: u.login)
    |> Repo.all()
  end
end
