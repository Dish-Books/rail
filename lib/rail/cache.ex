defmodule Rail.Cache do
  @moduledoc """
  Rail's cache, kept in ETS by Nebulex's generational local adapter, so what a page or a job reads outlives the process
  that read it. Functions cache through the `Nebulex.Caching` decorators rather than reading and writing keys by hand.
  The suite compiles it on Nebulex's nil adapter, since its tests run side by side and must not answer each other.
  """

  use Nebulex.Cache,
    otp_app: :rail,
    adapter: Application.compile_env(:rail, [__MODULE__, :adapter], Nebulex.Adapters.Local)
end
