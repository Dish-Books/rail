defmodule Rail.Tools.Utils.PodEnvTest do
  use ExUnit.Case, async: true

  import Rail.Tools.Utils.PodEnv

  test "a pod gets the variables asked for and mise's no-install switches, and nothing of Rail's own" do
    env = pod_env(%{"RAIL_MCP_TOKEN" => "tok", count: 2})

    assert %{"RAIL_MCP_TOKEN" => "tok", "count" => "2", "MISE_AUTO_INSTALL" => "false"} = env
    refute Map.has_key?(env, "HOME")
    refute Map.has_key?(env, "PATH")
    refute Map.has_key?(env, "TMPDIR")
  end
end
