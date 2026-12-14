defmodule Rail.Tools.Utils.BackendEnv do
  @moduledoc false

  alias Rail.Tools.Schemas.Backend

  @doc """
  Points a backend's CLI at its own config directory, and so its account, with auto-memory off for Learnings and background tasks off, as they held runs open.
  A resumed turn goes to whichever account has room, so the CLI may go on with a session another account began.
  """
  def backend_env(%Backend{} = backend) do
    %{
      Backend.env_var(:claude) => Backend.config_dir(backend),
      "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG" => "1",
      "CLAUDE_CODE_DISABLE_AUTO_MEMORY" => "1",
      "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS" => "1"
    }
  end
end
