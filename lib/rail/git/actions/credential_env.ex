defmodule Rail.Git.Actions.CredentialEnv do
  @moduledoc false

  alias Rail.Git
  alias Rail.GitHub.Client, as: GitHub
  alias Rail.Projects.Schemas.Project

  @helper ~S|!f() { echo username=x-access-token; echo "password=$RAIL_GIT_TOKEN"; }; f|
  @refused ~r/Authentication failed|Invalid username or password|returned error: 40[13]|Repository not found/

  @doc """
  Mints a token from `project`'s GitHub App installation and returns the
  environment that has git push with it.

  The token reaches git through a credential helper in the environment and never
  through argv, where `ps` would show it. Returns `{:ok, env}` or GitHub's error.
  """
  def credential_env(%Project{github_installation_id: installation_id}) do
    with {:ok, token} <- GitHub.installation_token(installation_id) do
      {:ok,
       %{
         "RAIL_GIT_TOKEN" => token,
         "GIT_CONFIG_COUNT" => "1",
         "GIT_CONFIG_KEY_0" => "credential.helper",
         "GIT_CONFIG_VALUE_0" => @helper,
         "GIT_TERMINAL_PROMPT" => "0"
       }}
    end
  end

  @doc """
  Calls `fun` with `project`'s git environment and returns what it returns. When git says GitHub refused the token,
  as it does once the token is revoked or the installation's access has changed since it was minted, the kept token
  is forgotten and `fun` is called once more with a new one. `fun` returns git's `{output, status}` or
  `{:error, output}`.
  """
  def with_credential_env(%Project{github_installation_id: installation_id} = project, fun) do
    with {:ok, env} <- Git.credential_env(project) do
      result = fun.(env)

      if refused?(result) do
        GitHub.forget_installation_token(installation_id)
        with {:ok, env} <- Git.credential_env(project), do: fun.(env)
      else
        result
      end
    end
  end

  defp refused?({:error, output}) when is_binary(output), do: output =~ @refused
  defp refused?({output, status}) when is_binary(output) and status != 0, do: output =~ @refused
  defp refused?(_result), do: false
end
