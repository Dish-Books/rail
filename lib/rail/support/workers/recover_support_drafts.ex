defmodule Rail.Support.Workers.RecoverSupportDrafts do
  @moduledoc """
  Runs `Rail.Support.recover_support_drafts/0` every minute, after `Rail.Support.Boot` ran it once at boot, so a
  draft no pass will finish is picked up again instead of reading as drafting forever.
  """
  use Oban.Worker, queue: :support, max_attempts: 1, unique: [period: 55]

  alias Rail.Support

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _counts = Support.recover_support_drafts()
    :ok
  end
end
