defmodule Rail.Pipeline.Utils.PassingCi do
  @moduledoc false

  import Rail.Pipeline.Utils.PlatformCi

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task

  @doc """
  What vouches for the commit `task`'s checkout is on now when CI has passed on it for every platform that runs CI, or
  nil: the CI run that passed on that very commit, the engineer's platform's first, or the commit alone when every
  platform's pass was carried forward from an earlier one. A pass for an earlier commit counts only for a platform
  nothing since has touched.
  """
  def passing_ci(%Task{} = task) do
    head = Git.branch_fingerprint(task)[:head_sha]

    # A commit git cannot name is one nothing vouches for.
    with "" <> head <- head,
         [_first | _rest] = platforms <- platform_ci(task, head),
         true <- Enum.all?(platforms, &(&1.state == :passed)) do
      platforms
      |> Enum.sort_by(&(&1.platform != Task.sandbox_platform(task)))
      |> Enum.find_value(head, &(&1.os_process.head_sha == head && &1.os_process))
    else
      _none_or_not_passing -> nil
    end
  end
end
