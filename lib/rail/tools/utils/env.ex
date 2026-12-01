defmodule Rail.Tools.Utils.Env do
  @moduledoc false

  import Rail.Tools.Utils.MergedPath

  @tool_vars [
    "COLORTERM",
    "DISABLE_AUTOUPDATER",
    "ERL_AFLAGS",
    "ERL_FLAGS",
    "ERL_ZFLAGS",
    "HOME",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "LANG",
    "LANGUAGE",
    "LOGNAME",
    "NO_PROXY",
    "SHELL",
    "SSH_AUTH_SOCK",
    "SSL_CERT_DIR",
    "SSL_CERT_FILE",
    "TERM",
    "TMPDIR",
    "TZ",
    "USER",
    "https_proxy",
    "http_proxy",
    "no_proxy"
  ]
  @tool_prefixes ["GIT_", "LC_", "MISE_", "XDG_"]

  @mise_vars %{
    "MISE_AUTO_INSTALL" => "false",
    "MISE_EXEC_AUTO_INSTALL" => "false",
    "MISE_NOT_FOUND_AUTO_INSTALL" => "false",
    "MISE_TASK_RUN_AUTO_INSTALL" => "false"
  }

  @doc """
  Builds the environment a tool process should run with: what the tools on this
  machine read from the current environment, with the tool PATH and mise told
  never to install a missing tool on its own, plus any extra variables. Nothing
  else of Rail's own reaches it.
  """
  def env(extra \\ %{})

  def env(nil), do: env(%{})

  def env(extra) when is_map(extra) or is_list(extra) do
    base =
      System.get_env()
      |> Map.filter(fn {key, _value} -> tool_var?(key) end)
      |> Map.merge(@mise_vars)
      |> Map.put("PATH", merged_path())

    Enum.reduce(extra, base, fn {key, value}, acc ->
      Map.put(acc, to_string(key), to_string(value))
    end)
  end

  @doc """
  Returns `env/1` as a list for the `:env` option of `System.cmd/3` or
  `Port.open/2`. Both only add to the BEAM's own environment, so each variable
  of Rail's that `env/1` leaves out is listed with `unset` (`nil` for
  `System.cmd/3`, `false` for `Port.open/2`) to leave it out of the child.
  """
  def env_list(extra, unset) when unset in [nil, false] do
    env = env(extra)
    unsets = for {key, _value} <- System.get_env(), not Map.has_key?(env, key), do: {key, unset}

    Map.to_list(env) ++ unsets
  end

  defp tool_var?(key), do: key in @tool_vars or String.starts_with?(key, @tool_prefixes)
end
