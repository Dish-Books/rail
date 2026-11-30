defmodule Rail.Tools.Actions.ListSandboxHosts do
  @moduledoc false

  import Rail.Tools.Utils.ReadSandboxHosts

  @doc """
  Every host sandboxes may run on, Rail's own first, with what each has and holds now. See
  `Rail.Tools.Utils.ReadSandboxHosts` for each entry's shape.
  """
  def list_sandbox_hosts, do: read_sandbox_hosts()
end
