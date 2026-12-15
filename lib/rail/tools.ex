defmodule Rail.Tools do
  @moduledoc """
  Public context for the external CLI tools Rail drives: the backends it knows
  how to run, the accounts signed in to them, the OS processes they run in, and
  the streams those processes write.
  """

  use Rail.PermissionsDecorator
  use Supervisor
  use Rail.TracingDecorator

  alias Rail.Tools.Actions

  @decorate_all span(
                  except: [
                    :start_link,
                    :init,
                    :run,
                    :build_command,
                    :parse_stream,
                    :plain_text,
                    :get_browser_frame
                  ]
                )

  @doc """
  Starts the processes this context owns: the registries followers and browser
  sessions name themselves in, the supervisors they run under, and the boot-time
  adoption pass.
  """
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Rail.Tools.FollowerRegistry},
      {Registry, keys: :unique, name: Rail.Tools.RunnerRegistry},
      {Registry, keys: :unique, name: Rail.Tools.HostRegistry},
      Rail.Tools.FollowerSupervisor,
      {DynamicSupervisor, name: Rail.Tools.LoginSupervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: Rail.Tools.BrowserRegistry},
      {Registry, keys: :unique, name: Rail.Tools.BridgeRegistry},
      {DynamicSupervisor, name: Rail.Tools.BridgeSupervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: Rail.Tools.RecorderRegistry},
      {DynamicSupervisor, name: Rail.Tools.BrowserSupervisor, strategy: :one_for_one},
      Rail.Tools.Boot
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defdelegate run(executable, args, opts \\ []), to: Actions.Run
  defdelegate build_command(executable, args, opts \\ []), to: Actions.BuildCommand
  defdelegate run_agent(role, argv, opts), to: Actions.RunAgent
  defdelegate agent_failure_reason(output), to: Actions.AgentFailureReason
  defdelegate os_process_alive?(pid), to: Actions.OsProcessAlive
  defdelegate terminate_os_process(pid, opts \\ []), to: Actions.TerminateOsProcess

  defdelegate start_browser_session(task, name, opts \\ []), to: Actions.StartBrowserSession
  defdelegate get_browser_session(task, name), to: Actions.GetBrowserSession
  defdelegate get_browser_frame(task, name), to: Actions.GetBrowserFrame
  defdelegate get_browser_url(task, name), to: Actions.GetBrowserUrl
  defdelegate stop_browser_session(task, name \\ nil), to: Actions.StopBrowserSession
  defdelegate list_browser_contexts(task), to: Actions.ListBrowserContexts
  defdelegate reconcile_browser_sessions(opts \\ []), to: Actions.ReconcileBrowserSessions

  defdelegate capture_browser_evidence(session, name, opts \\ []), to: Actions.CaptureBrowserEvidence
  defdelegate capture_device_evidence(os_process, name, opts \\ []), to: Actions.CaptureDeviceEvidence

  defdelegate list_browser_sessions(task), to: Actions.ListBrowserSessions

  defdelegate start_browser_recording(task, name), to: Actions.StartBrowserRecording
  defdelegate get_browser_recording(task), to: Actions.GetBrowserRecording
  defdelegate stop_browser_recording(task), to: Actions.StopBrowserRecording
  defdelegate encode_recording(directory, marks, timing, cuts), to: Actions.EncodeRecording
  defdelegate extract_recording_frames(video, directory), to: Actions.ExtractRecordingFrames
  defdelegate record_voice_over(directory, lines), to: Actions.RecordVoiceOver
  defdelegate mix_voice_over(directory, starts_ms), to: Actions.MixVoiceOver

  defdelegate build_args(opts), to: Actions.BuildArgs
  defdelegate start_os_process(run, argv), to: Actions.StartOsProcess
  defdelegate start_after_usage_reset(os_process_id), to: Actions.StartAfterUsageReset
  defdelegate get_usage_wait(run), to: Actions.GetUsageWait
  defdelegate start_command_process(run, kind, command, opts \\ []), to: Actions.StartCommandProcess
  defdelegate run_in_sandbox(os_process, command, opts \\ []), to: Actions.RunInSandbox
  defdelegate run_device(os_process, action, opts \\ []), to: Actions.RunDevice
  defdelegate call_sandbox(task, method, params, opts \\ []), to: Actions.CallSandbox
  defdelegate fetch_scratch_file(task, path, opts \\ []), to: Actions.FetchScratchFile
  defdelegate put_scratch_file(task, path, data, opts \\ []), to: Actions.PutScratchFile
  defdelegate get_sandbox_file(task, path), to: Actions.GetSandboxFile
  defdelegate put_sandbox_files(task, files), to: Actions.PutSandboxFiles
  defdelegate end_task_sandbox(task), to: Actions.EndTaskSandbox
  defdelegate start_task_sandbox(task), to: Actions.StartTaskSandbox
  defdelegate grant_mac(os_process, opts \\ []), to: Actions.GrantMac
  defdelegate release_mac(os_process), to: Actions.ReleaseMac
  defdelegate ssh_authority_public_key(), to: Actions.SshAuthorityPublicKey
  defdelegate stop_os_process(scope, os_process, opts \\ []), to: Actions.StopOsProcess
  defdelegate get_os_process(id), to: Actions.GetOsProcess
  defdelegate get_active_os_process(run), to: Actions.GetActiveOsProcess
  defdelegate list_os_processes(opts \\ []), to: Actions.ListOsProcesses
  defdelegate get_waiting_process(run), to: Actions.GetWaitingProcess
  defdelegate list_sandbox_hosts(), to: Actions.ListSandboxHosts
  defdelegate refresh_host_caches(project), to: Actions.RefreshHostCaches
  defdelegate host_archive_clone(project_id, commit), to: Actions.HostArchiveClone
  defdelegate parse_stream(cli, lines, opts \\ []), to: Actions.ParseStream
  defdelegate plain_text(text), to: Actions.PlainText

  defdelegate list_backends(), to: Actions.ListBackends
  defdelegate list_models(), to: Actions.ListModels
  defdelegate get_backend(name), to: Actions.GetBackend
  defdelegate refresh_usage(), to: Actions.RefreshUsage
  defdelegate mark_backend_used_up(backend_id, limit), to: Actions.MarkBackendUsedUp

  @decorate can?(resource: :backends, action: :manage)
  defdelegate create_backend(scope, attrs), to: Actions.CreateBackend

  @decorate can?(resource: :backends, action: :manage)
  defdelegate update_backend(scope, backend, attrs), to: Actions.UpdateBackend

  @decorate can?(resource: :backends, action: :manage)
  defdelegate start_backend_login(scope, backend, owner \\ self()), to: Actions.StartBackendLogin

  @decorate can?(resource: :backends, action: :manage)
  defdelegate submit_backend_login_code(scope, session, code), to: Actions.SubmitBackendLoginCode

  @decorate can?(resource: :backends, action: :manage)
  defdelegate cancel_backend_login(scope, session), to: Actions.CancelBackendLogin

  @decorate can?(resource: :backends, action: :manage)
  defdelegate logout_backend(scope, backend), to: Actions.LogoutBackend

  @decorate can?(resource: :sandbox_hosts, action: :manage)
  defdelegate create_sandbox_host(scope, attrs), to: Actions.CreateSandboxHost

  @decorate can?(resource: :sandbox_hosts, action: :manage)
  defdelegate update_sandbox_host(scope, host, attrs), to: Actions.UpdateSandboxHost

  @decorate can?(resource: :sandbox_hosts, action: :manage)
  defdelegate reset_sandbox_host_token(scope, host), to: Actions.ResetSandboxHostToken

  @decorate can?(resource: :sandbox_hosts, action: :manage)
  defdelegate remove_sandbox_host(scope, host), to: Actions.RemoveSandboxHost
end
