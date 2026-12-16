defmodule Rail.Issues.Actions.AssetKey do
  @moduledoc false

  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Tracker

  @doc "The key in Rail's bucket of the file named `name` the tracker holds for `issue`, or nil for a name it never gave."
  def asset_key(%Issue{} = issue, name) when is_binary(name), do: Tracker.asset_key(issue, name)
end
