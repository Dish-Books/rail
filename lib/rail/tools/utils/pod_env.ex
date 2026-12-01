defmodule Rail.Tools.Utils.PodEnv do
  @moduledoc false

  @mise_vars %{
    "MISE_AUTO_INSTALL" => "false",
    "MISE_EXEC_AUTO_INSTALL" => "false",
    "MISE_NOT_FOUND_AUTO_INSTALL" => "false",
    "MISE_TASK_RUN_AUTO_INSTALL" => "false"
  }

  @doc """
  The variables a command in a pod gets beyond its image's own: `extra`, and mise told never to install a missing
  tool. Nothing of Rail's own environment reaches a pod.
  """
  def pod_env(extra) when is_map(extra) or is_list(extra) do
    Enum.reduce(extra, @mise_vars, fn {key, value}, acc -> Map.put(acc, to_string(key), to_string(value)) end)
  end
end
