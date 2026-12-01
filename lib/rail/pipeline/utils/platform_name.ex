defmodule Rail.Pipeline.Utils.PlatformName do
  @moduledoc false

  @doc "How a platform is named to people and agents."
  def platform_name(:web), do: "web"
  def platform_name(:ios), do: "iOS"
  def platform_name(:android), do: "Android"
end
