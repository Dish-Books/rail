defmodule Rail.Git.Actions.CredentialEnvTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  test "has git push with a token minted from the project's installation" do
    Req.Test.expect(Client, fn conn ->
      assert conn.request_path == "/app/installations/47031/access_tokens"
      Req.Test.json(conn, %{"token" => "ghs_installation_token"})
    end)

    assert {:ok, %{"RAIL_GIT_TOKEN" => "ghs_installation_token", "GIT_CONFIG_KEY_0" => "credential.helper"}} =
             Git.credential_env(%Project{github_installation_id: 47_031})
  end

  test "says so when GitHub will not mint one" do
    Req.Test.expect(Client, fn conn ->
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
    end)

    assert {:error, {:github_api_error, 404, _body}} = Git.credential_env(%Project{github_installation_id: 47_032})
  end

  test "runs git once more on a new token when GitHub refused the one it had, and only then" do
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_revoked"}))
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_fresh"}))
    project = %Project{github_installation_id: 47_033}
    refused = "remote: Invalid username or password.\nfatal: Authentication failed for 'https://github.com/o/r.git/'"

    push = fn %{"RAIL_GIT_TOKEN" => token} ->
      send(self(), {:pushed_with, token})
      if token == "ghs_revoked", do: {refused, 128}, else: {"", 0}
    end

    assert {"", 0} = Git.with_credential_env(project, push)
    assert_received {:pushed_with, "ghs_revoked"}
    assert_received {:pushed_with, "ghs_fresh"}

    Req.Test.expect(Client, 2, &Req.Test.json(&1, %{"token" => "ghs_installation_token"}))
    hidden = {:error, "remote: Repository not found.\nfatal: repository 'https://github.com/o/r.git/' not found"}
    assert ^hidden = Git.with_credential_env(project, fn _env -> hidden end)

    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_installation_token"}))
    gone = {"fatal: couldn't find remote ref refs/heads/gone", 128}
    assert ^gone = Git.with_credential_env(project, fn _env -> gone end)

    Req.Test.expect(Client, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})))
    assert {:error, {:github_api_error, 404, _body}} = Git.with_credential_env(project, fn _env -> flunk() end)
  end
end
