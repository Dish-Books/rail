defmodule Rail.Tools.Actions.BuildCommand do
  @moduledoc false

  import Rail.Tools.Utils.Env
  import Rail.Tools.Utils.MergedPath

  @separator ":"
  @cache_term {__MODULE__, :resolved}

  @doc """
  What `Rail.Tools.run/3` runs for `executable` and `args`: `{path, args, env}`, the executable resolved on the tool
  PATH, its arguments, and the whole environment it gets, git's hardening included. Takes `:env` and `:cd` as `run/3`
  does, for whoever spawns the command itself; any variable of Rail's not in `env` is to be left out of it.
  """
  def build_command(executable, args, opts \\ []) when is_binary(executable) and is_list(args) do
    cd = Keyword.get(opts, :cd)
    extra = tool_env(executable, Keyword.get(opts, :env, %{}), args, cd)

    {resolve(executable), tool_args(executable, args), env(extra)}
  end

  @git_config [
    {"core.hooksPath", "/dev/null"},
    {"core.fsmonitor", "false"},
    {"core.sshCommand", "ssh"},
    {"core.askPass", ""},
    {"credential.helper", ""},
    {"log.showSignature", "false"},
    {"submodule.recurse", "false"},
    {"diff.submodule", "short"},
    {"remote.origin.uploadpack", "git-upload-pack"},
    {"remote.origin.receivepack", "git-receive-pack"},
    {"http.lowSpeedLimit", "1000"},
    {"http.lowSpeedTime", "60"}
  ]

  @git_env %{
    "GIT_OPTIONAL_LOCKS" => "0",
    "GIT_ALLOW_PROTOCOL" => "file:http:https:ssh",
    "GIT_NO_REPLACE_OBJECTS" => "1"
  }

  defp tool_env("git", env, args, cd) do
    env = Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)
    count = env |> Map.get("GIT_CONFIG_COUNT", "0") |> String.to_integer()
    callers = for i <- 0..(count - 1)//1, do: {env["GIT_CONFIG_KEY_#{i}"], env["GIT_CONFIG_VALUE_#{i}"]}
    own = Map.reject(env, fn {key, _value} -> key =~ ~r/^GIT_CONFIG_(COUNT|KEY_\d+|VALUE_\d+)$/ end)
    parameters = Enum.map_join(@git_config ++ callers, " ", fn {key, value} -> quoted(key) <> "=" <> quoted(value) end)

    @git_env
    |> Map.merge(own)
    |> Map.update("GIT_CONFIG_PARAMETERS", parameters, &(parameters <> " " <> &1))
    |> common_dir(args, cd)
  end

  defp tool_env(_executable, env, _args, _cd), do: Map.new(env)

  defp common_dir(env, [command | _args], cd) when is_binary(cd) and command not in ["clone", "init"] do
    git_dir = Path.expand(".git", cd)
    if File.dir?(git_dir), do: Map.put_new(env, "GIT_COMMON_DIR", git_dir), else: env
  end

  defp common_dir(env, _args, _cd), do: env

  defp quoted(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  defp tool_args("git", ["diff" | rest]), do: ["diff", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all" | rest]

  defp tool_args("git", [command | rest]) when command in ["log", "show"],
    do: [command, "--no-ext-diff", "--no-textconv" | rest]

  defp tool_args("git", ["status" | rest]), do: ["status", "--ignore-submodules=all" | rest]
  defp tool_args("git", ["fetch" | rest]), do: ["fetch", "--no-recurse-submodules" | rest]

  defp tool_args(_executable, args), do: args

  defp resolve(executable) do
    if String.contains?(executable, "/") do
      executable
    else
      resolve_once(merged_path(), executable)
    end
  end

  defp resolve_once(path, executable) do
    cache = :persistent_term.get(@cache_term, %{})
    key = {path, executable}

    case Map.fetch(cache, key) do
      {:ok, resolved} ->
        resolved

      :error ->
        resolved = scan(path, executable)
        :persistent_term.put(@cache_term, Map.put(cache, key, resolved))
        resolved
    end
  end

  defp scan(path, executable) do
    path
    |> String.split(@separator)
    |> Enum.find_value(executable, fn dir ->
      candidate = Path.join(dir, executable)
      if executable?(candidate), do: candidate
    end)
  end

  defp executable?(candidate) do
    case File.stat(candidate) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _other -> false
    end
  end
end
