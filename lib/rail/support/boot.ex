defmodule Rail.Support.Boot do
  @moduledoc """
  Recovers support drafts once as Rail boots, so a pass a deploy cut off starts again on the new node right away.
  """
  use Task, restart: :transient

  alias Rail.Support

  @doc """
  Starts the recovery as a task in the supervision tree, unless adoption on boot is turned off.
  """
  def start_link(_opts \\ []) do
    if Rail.adopt_on_boot?() do
      Task.start_link(Support, :recover_support_drafts, [])
    else
      :ignore
    end
  end
end
