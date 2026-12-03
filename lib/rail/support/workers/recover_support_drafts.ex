defmodule Rail.Support.Workers.RecoverSupportDrafts do
  @moduledoc """
  Runs `Rail.Support.recover_support_drafts/0` every minute, so a draft whose pass a deploy cut off is picked up
  again instead of reading as drafting forever.
  """
  use Oban.Worker, queue: :support, max_attempts: 1, unique: [period: 55]

  alias Rail.Support

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _counts = Support.recover_support_drafts()
    :ok
  end
end
