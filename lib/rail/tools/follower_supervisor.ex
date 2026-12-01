defmodule Rail.Tools.FollowerSupervisor do
  @moduledoc """
  DynamicSupervisor managing live Follower GenServers.
  """
  use DynamicSupervisor

  alias Rail.Tools.Follower
  alias Rail.Tools.Schemas.OsProcess

  def start_link(init_arg \\ []) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc """
  Starts a new Follower process for `os_process`.

  The row says everything about what to follow -- its run, its sandbox and the
  CLI whose stream format it speaks -- so it must arrive with `run` preloaded
  down to its `role`, and `opts` carries only the tick intervals.
  """
  # A process can be followed already: Boot may have adopted it first. That Follower is the one.
  def start_follower(%OsProcess{} = os_process, opts \\ []) when is_list(opts) do
    case DynamicSupervisor.start_child(__MODULE__, {Follower, {os_process, opts}}) do
      {:ok, follower_pid} ->
        {:ok, follower_pid}

      {:error, {:already_started, follower_pid}} ->
        {:ok, follower_pid}

      # coveralls-ignore-start (a Follower that refuses to start, which nothing
      # in its own init can bring about)
      {:error, reason} ->
        {:error, reason}
        # coveralls-ignore-stop
    end
  end

  @doc """
  Terminates a follower child.
  """
  def stop_follower(pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(__MODULE__, pid)
  end
end
