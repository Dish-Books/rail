defmodule Rail.Tools.Actions.MarkBackendUsedUp do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend

  @doc """
  Marks the window a turn on `backend_id` hit, `limit` as the turn's stream gave it, used up until it resets, so the
  next turn goes to another account. Returns `{:ok, backend}`, or `{:error, :backend_not_found}`.
  """
  def mark_backend_used_up(backend_id, %{type: type, resets_at: resets_at}) when is_binary(backend_id) do
    case Repo.get(Backend, backend_id) do
      %Backend{} = backend -> Repo.update(Backend.used_up_changeset(backend, type, resets_at))
      nil -> {:error, :backend_not_found}
    end
  end

  def mark_backend_used_up(_no_backend, _limit), do: {:error, :backend_not_found}
end
