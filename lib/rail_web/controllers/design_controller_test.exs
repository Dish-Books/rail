defmodule RailWeb.DesignControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_design_controller",
        login: "design_controller_user",
        email: "design_controller_user@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Design Controller"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    bucket = stub_bucket()
    put_design(task, [%{key: "cards", title: "Cards", html: "<h1>Cards</h1>", png: "png bytes"}], bucket: bucket)
    put_bucket_object(bucket, "tasks/#{task.id}/design/stray.html", "text/html", "<h1>Not an option</h1>")
    page = "tasks/#{task.id}/design/cards.html"

    %{conn: log_in_user(conn, user), task: task, bucket: bucket, page: page}
  end

  test "serves an option's page sandboxed away from Rail's origin", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/design/cards")

    assert html_response(conn, 200) == "<h1>Cards</h1>"
    assert get_resp_header(conn, "content-security-policy") == ["sandbox allow-scripts"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
  end

  test "asked with comments=1, the page ends with the overlay's script under the same sandbox", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/design/cards?v=abc&comments=1")

    assert html_response(conn, 200) ==
             ~s(<h1>Cards</h1><script src="/assets/design_overlay.js" data-rail-overlay></script>\n)

    assert get_resp_header(conn, "content-security-policy") == ["sandbox allow-scripts"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
  end

  test "asked without comments=1, as the frame asks before a pick, the page is served exactly as saved", %{
    conn: conn,
    task: task
  } do
    for query <- [%{}, %{"comments" => "0"}, %{"comments" => "true"}] do
      assert conn |> get(~p"/tasks/#{task.id}/design/cards?#{query}") |> html_response(200) == "<h1>Cards</h1>"
    end
  end

  test "a page linking Rail's kit by its local address loads the kit from Rail's own origin", %{
    conn: conn,
    task: task,
    bucket: bucket,
    page: page
  } do
    local = "http://localhost:#{RailWeb.Endpoint.config(:http)[:port]}/design-kit"

    put_bucket_object(
      bucket,
      page,
      "text/html",
      ~s(<script src="#{local}/tailwind.js"></script><link rel="stylesheet" href="#{local}/phosphor.css"><h1>Cards</h1>)
    )

    for query <- [%{}, %{"comments" => "1"}] do
      html = conn |> get(~p"/tasks/#{task.id}/design/cards?#{query}") |> html_response(200)

      assert html =~
               ~s(<script src="/design-kit/tailwind.js"></script><link rel="stylesheet" href="/design-kit/phosphor.css"><h1>Cards</h1>)

      refute html =~ "localhost"
    end

    put_bucket_object(
      bucket,
      page,
      "text/html",
      ~s(<script src="file:///srv/rail/scratch/t1/design-kit/tailwind.js"></script>)
    )

    html = conn |> get(~p"/tasks/#{task.id}/design/cards") |> html_response(200)
    assert html =~ ~s(<script src="/design-kit/tailwind.js"></script>)
    refute html =~ "file://"
  end

  test "a page saved linking the CDNs is served exactly as saved", %{
    conn: conn,
    task: task,
    bucket: bucket,
    page: path
  } do
    page =
      ~s(<script src="https://cdn.jsdelivr.net/npm/@tailwindcss/browser@4"></script><link rel="stylesheet" href="https://unpkg.com/@phosphor-icons/web@2.1.1/src/regular/style.css"><h1>Cards</h1>)

    put_bucket_object(bucket, path, "text/html", page)

    assert conn |> get(~p"/tasks/#{task.id}/design/cards") |> html_response(200) == page
  end

  test "a page asked for at an earlier version is served as it is now", %{
    conn: conn,
    task: task,
    bucket: bucket,
    page: page
  } do
    %{options: [%{html_version: before}]} = Pipeline.read_design(task)
    put_bucket_object(bucket, page, "text/html", "<h1>Cards, without the links</h1>")

    conn = get(conn, ~p"/tasks/#{task.id}/design/cards?v=#{before}")

    assert html_response(conn, 200) == "<h1>Cards, without the links</h1>"
  end

  test "serves an option's screenshot", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/design/cards/screenshot")

    assert response(conn, 200) == "png bytes"
    assert response_content_type(conn, :png) =~ "image/png"
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
  end

  test "serves no option the designer did not save, nor one the bucket lost", %{
    conn: conn,
    task: task,
    bucket: bucket
  } do
    assert conn |> get(~p"/tasks/#{task.id}/design/stray") |> response(404)
    assert conn |> get(~p"/tasks/tsk_missing/design/cards") |> response(404)

    delete_bucket_object(bucket, "tasks/#{task.id}/design/cards.png")
    assert conn |> get(~p"/tasks/#{task.id}/design/cards/screenshot") |> response(404)
  end

  test "an option of a task in a project the user cannot access is not found", %{conn: conn, task: task} do
    {:ok, outsider} =
      Users.register_oauth_user(%{
        github_id: "gh_outsider",
        login: "outsider-design-controller",
        email: "outsider-design-controller@example.com"
      })

    {:ok, outsider} = Users.update_user(system_scope(), outsider, %{project_ids: ["prj_other"]})
    conn = log_in_user(conn, outsider)

    assert conn |> get(~p"/tasks/#{task.id}/design/cards") |> response(404) == "Not found"
    assert conn |> get(~p"/tasks/#{task.id}/design/cards/screenshot") |> response(404) == "Not found"
  end
end
