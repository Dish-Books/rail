defmodule Rail.Learnings.Utils.RunCuratorRole do
  @moduledoc """
  Runs a project's curator role to completion in a directory and reads back the
  `result.json` it writes there. Like a triage pass, it is not a pipeline run.
  """

  alias Rail.Pipeline
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools

  @timeout to_timeout(minute: 30)

  @doc """
  Runs the curator over `brief` in `dir`, which it writes, and `read_only_mounts`, which it only reads. Returns
  `{:ok, result}`, or an error naming why there is none: a failed agent is `{:error, {:exit, code, reason}}`, with the
  reason it gave or `nil`, and a curator that waits for usage `{:error, {:waiting_for_usage, resets_at}}`.
  """
  def run_curator_role(%Project{id: project_id}, dir, brief, read_only_mounts) when is_list(read_only_mounts) do
    result = Path.join(dir, "result.json")

    with {:ok, role} <- role(project_id),
         :ok <- File.mkdir_p(dir),
         _cleared = File.rm(result),
         {:ok, _output} <- agent(role, dir, brief, read_only_mounts, result),
         {:ok, content} <- File.read(result),
         {:ok, %{} = decoded} <- Jason.decode(content) do
      {:ok, decoded}
    else
      {:error, reason} when reason in [:no_role, :timeout, :dispatch_disabled, :backend_signed_out] -> {:error, reason}
      {:error, {:exit, code, output}} -> {:error, {:exit, code, Tools.agent_failure_reason(output)}}
      {:error, {:waiting_for_usage, %DateTime{}} = wait} -> {:error, wait}
      {:error, no_account} when is_binary(no_account) -> {:error, no_account}
      _missing_or_malformed -> {:error, :unreadable}
    end
  end

  defp role(project_id) do
    case Roles.get_role(project_id: project_id, stage: :curator) do
      {:ok, role} -> {:ok, role}
      {:error, :role_not_found} -> {:error, :no_role}
    end
  end

  defp agent(role, dir, brief, read_only_mounts, result) do
    prompt = Pipeline.build_prompt(context_snippet: brief)

    args =
      Tools.build_args(
        prompt: prompt,
        model: role.model,
        reasoning_effort: to_string(role.reasoning_effort || :high),
        system_prompt: role.system_prompt,
        work_dir: dir
      )

    Tools.run_agent(role, args, cd: dir, read_only_mounts: read_only_mounts, result_path: result, timeout: @timeout)
  end
end
