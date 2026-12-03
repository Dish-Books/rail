defmodule Rail.Tools.Actions.LogoutBackendTest do
  use Rail.DataCase, async: true

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend

  test "signs out the account stored on the backend, in its own config directory, and forgets its login" do
    scope = system_scope()
    backend = Repo.insert!(Backend.changeset(%Backend{}, %{name: :claude, executable_path: "/usr/bin/claude"}))

    backend =
      Repo.update!(
        Backend.usage_changeset(backend, %{
          status: :ready,
          account_label: "me@example.com",
          account_detail: "max",
          fetched_at: DateTime.utc_now(),
          usage: [%{name: "Session", details: %{}}]
        })
      )

    backend =
      Repo.update!(
        Backend.login_changeset(backend, %{
          credentials: ~s({"claudeAiOauth":{"accessToken":"t"}}),
          oauth_account: %{"emailAddress" => "me@example.com"}
        })
      )

    config_dir = Backend.config_dir(backend)
    on_exit(fn -> File.rm_rf(config_dir) end)
    test_pid = self()

    stub(Tools, :run, fn "/usr/bin/claude", ["auth", "logout"], opts ->
      send(test_pid, {:env, opts[:env], File.read!(Path.join(config_dir, ".credentials.json"))})
      File.rm!(Path.join(config_dir, ".credentials.json"))
      File.write!(Path.join(config_dir, ".claude.json"), "{}")
      {"Successfully logged out\n", 0}
    end)

    assert {:ok,
            %Backend{
              status: :signed_out,
              account_label: nil,
              account_detail: nil,
              usage: [],
              fetched_at: nil,
              credentials: nil,
              oauth_account: nil
            }} = Tools.logout_backend(scope, backend)

    assert_received {:env, %{"CLAUDE_CONFIG_DIR" => ^config_dir}, ~s({"claudeAiOauth":{"accessToken":"t"}})}
    assert %Backend{status: :signed_out, account_label: nil} = Repo.get!(Backend, backend.id)

    stub(Tools, :run, fn _exe, _args, _opts -> {"Not logged in\n", 1} end)
    assert {:error, "Not logged in"} = Tools.logout_backend(scope, backend)

    stub(Tools, :run, fn _exe, _args, _opts -> {:error, :timeout} end)
    assert {:error, :timeout} = Tools.logout_backend(scope, backend)
  end
end
