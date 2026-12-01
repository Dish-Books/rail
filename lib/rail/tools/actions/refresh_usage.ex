defmodule Rail.Tools.Actions.RefreshUsage do
  @moduledoc false

  import Rail.Tools.Utils.AnnounceLostSession

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Claude
  alias Rail.Tools.Schemas.Backend

  def refresh_usage do
    tasks =
      for %Backend{} = backend <- Tools.list_backends() do
        {backend, Task.async(fn -> Claude.probe(backend) end)}
      end

    {:ok, Enum.map(tasks, &await_usage/1)}
  end

  defp await_usage({backend, task}) do
    attrs = task |> Task.await(35_000) |> track_session(backend)
    refreshed = backend |> Backend.usage_changeset(attrs) |> Repo.update!()
    if is_nil(backend.session_lost_at) and refreshed.session_lost_at, do: announce_lost_session(refreshed)
    refreshed
  end

  defp track_session(%{status: :signed_out} = attrs, %Backend{status: :ready}),
    do: Map.put(attrs, :session_lost_at, DateTime.utc_now())

  defp track_session(%{status: :ready} = attrs, %Backend{}), do: Map.put(attrs, :session_lost_at, nil)

  defp track_session(attrs, _backend), do: attrs
end
