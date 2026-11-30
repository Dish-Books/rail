defmodule RailWeb.IssueAssetControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Clients.ObjectStorage
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_issue_asset",
        login: "issue_asset_user",
        email: "issue_asset_user@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Issue Asset Issue"})

    %{conn: log_in_user(conn, user), user: user, issue: issue}
  end

  test "a support person is sent to Support rather than served", %{conn: conn, user: user, issue: issue} do
    {:ok, user} = Users.update_user(system_scope(), user, %{role: :support})

    conn = get(log_in_user(conn, user), ~p"/issues/#{issue.id}/assets/ws_id/issue_id/screenshot.png")

    assert redirected_to(conn) == ~p"/support"
  end

  test "an issue that is not there has no files", %{conn: conn} do
    conn = get(conn, ~p"/issues/iss_missing/assets/ws_id/screenshot.png")

    assert response(conn, 404) == "Not found"
  end

  test "an issue in a project the user cannot access has no files, while an admin is served", %{
    conn: conn,
    issue: issue
  } do
    name = "#{Ecto.UUID.generate()}-screenshot.png"

    {:ok, outsider} =
      Users.register_oauth_user(%{
        github_id: "gh_outsider",
        login: "outsider-issue-asset-controller",
        email: "outsider-issue-asset-controller@example.com"
      })

    {:ok, outsider} = Users.update_user(system_scope(), outsider, %{project_ids: ["prj_other"]})
    conn = log_in_user(conn, outsider)

    assert conn |> get("/issues/#{issue.id}/assets/#{name}") |> response(404) == "Not found"

    {:ok, admin} =
      Users.register_oauth_user(%{
        github_id: "gh_asset_admin",
        login: "asset_admin",
        email: "a-issue-asset-controller@x.com",
        admin: true
      })

    Req.Test.expect(ObjectStorage, fn r2 ->
      r2 |> Plug.Conn.put_resp_content_type("image/png", nil) |> Plug.Conn.send_resp(200, "PNG_BYTES")
    end)

    assert conn |> log_in_user(admin) |> get("/issues/#{issue.id}/assets/#{name}") |> response(200) == "PNG_BYTES"
  end

  test "serves an issue's file from the bucket, and none through another issue's address", %{conn: conn} do
    n = System.unique_integer([:positive])

    {:ok, local} =
      Projects.create_project(system_scope(), %{
        name: "Kept in Rail",
        github_repo: "example/asset-#{n}",
        github_installation_id: 1,
        key: "AST#{n}",
        default_branch: "main",
        clone_path: "/tmp/asset-#{n}"
      })

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gh_local_asset", login: "local_asset", email: "local_asset@example.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [local.id]})
    {:ok, %Issue{id: issue_id}} = Issues.create_issue(system_scope(), local, %{title: "Has a screenshot"})
    {:ok, %Issue{id: other_id}} = Issues.create_issue(system_scope(), local, %{title: "Has none"})
    name = "#{Ecto.UUID.generate()}-AST-1-chips.png"
    conn = log_in_user(conn, user)

    path = "/rail_bucket/#{issue_id}/#{name}"

    Req.Test.expect(ObjectStorage, fn r2 ->
      assert %Plug.Conn{method: "GET", request_path: ^path} = r2

      r2
      |> Plug.Conn.put_resp_content_type("image/png", nil)
      |> Plug.Conn.send_resp(200, "PNG_BYTES")
    end)

    served = get(conn, "/issues/#{issue_id}/assets/#{name}")
    assert response(served, 200) == "PNG_BYTES"
    assert response_content_type(served, :png) =~ "image/png"
    # A person uploads these, so none may run script as Rail when opened on its own.
    assert ["nosniff"] = get_resp_header(served, "x-content-type-options")
    assert ["sandbox"] = get_resp_header(served, "content-security-policy")
    assert [] = get_resp_header(served, "content-disposition")

    other_path = "/rail_bucket/#{other_id}/#{name}"

    Req.Test.expect(ObjectStorage, fn r2 ->
      assert %Plug.Conn{request_path: ^other_path} = r2
      Plug.Conn.send_resp(r2, 404, "NoSuchKey")
    end)

    assert conn |> get("/issues/#{other_id}/assets/#{name}") |> response(404) == "Not found"
    assert conn |> get("/issues/#{other_id}/assets/#{issue_id}/#{name}") |> response(404) == "Not found"
    assert conn |> get("/issues/#{other_id}/assets/../#{issue_id}/#{name}") |> response(404) == "Not found"

    # A query never reaches the bucket, so it cannot turn the fetch into a listing of the bucket.
    Req.Test.expect(ObjectStorage, fn r2 ->
      assert %Plug.Conn{request_path: ^path, query_string: ""} = r2
      Plug.Conn.send_resp(r2, 200, "PNG_BYTES")
    end)

    assert conn |> get("/issues/#{issue_id}/assets/#{name}?list-type=2") |> response(200) == "PNG_BYTES"
    assert conn |> get("/issues/#{issue_id}/assets/") |> response(404) == "Not found"

    {:ok, outsider} =
      Users.register_oauth_user(%{github_id: "gh_local_out", login: "local_out", email: "local_out@example.com"})

    assert conn |> log_in_user(outsider) |> get("/issues/#{issue_id}/assets/#{name}") |> response(404) == "Not found"
  end

  test "serves an issue's PDF as a download, still sandboxed", %{conn: conn} do
    n = System.unique_integer([:positive])

    {:ok, local} =
      Projects.create_project(system_scope(), %{
        name: "Kept in Rail",
        github_repo: "example/pdf-#{n}",
        github_installation_id: 1,
        key: "PDF#{n}",
        default_branch: "main",
        clone_path: "/tmp/pdf-#{n}"
      })

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gh_local_pdf", login: "local_pdf", email: "local_pdf@example.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [local.id]})
    {:ok, %Issue{id: issue_id}} = Issues.create_issue(system_scope(), local, %{title: "Has a spec"})
    name = "#{Ecto.UUID.generate()}-spec.pdf"

    Req.Test.expect(ObjectStorage, fn r2 ->
      r2 |> Plug.Conn.put_resp_content_type("application/pdf", nil) |> Plug.Conn.send_resp(200, "%PDF-1.7")
    end)

    served = conn |> log_in_user(user) |> get("/issues/#{issue_id}/assets/#{name}")
    assert response(served, 200) == "%PDF-1.7"
    assert ["attachment"] = get_resp_header(served, "content-disposition")
    assert ["nosniff"] = get_resp_header(served, "x-content-type-options")
    assert ["sandbox"] = get_resp_header(served, "content-security-policy")
  end
end
