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
    design_dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(design_dir)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    File.write!(Path.join(design_dir, "manifest.json"), ~s({"options": [{"key": "cards", "title": "Cards"}]}))
    File.write!(Path.join(design_dir, "cards.html"), "<h1>Cards</h1>")
    File.write!(Path.join(design_dir, "cards.png"), "png bytes")
    File.write!(Path.join(design_dir, "stray.html"), "<h1>Not an option</h1>")

    %{conn: log_in_user(conn, user), task: task, design_dir: design_dir}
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
    design_dir: dir
  } do
    local = "http://localhost:#{RailWeb.Endpoint.config(:http)[:port]}/design-kit"

    File.write!(
      Path.join(dir, "cards.html"),
      ~s(<script src="#{local}/tailwind.js"></script><link rel="stylesheet" href="#{local}/phosphor.css"><h1>Cards</h1>)
    )

    for query <- [%{}, %{"comments" => "1"}] do
      html = conn |> get(~p"/tasks/#{task.id}/design/cards?#{query}") |> html_response(200)

      assert html =~
               ~s(<script src="/design-kit/tailwind.js"></script><link rel="stylesheet" href="/design-kit/phosphor.css"><h1>Cards</h1>)

      refute html =~ "localhost"
    end

    # A sandbox's page loads the kit from the copy in its scratch folder.
    File.write!(
      Path.join(dir, "cards.html"),
      ~s(<script src="file:///srv/rail/scratch/t1/design-kit/tailwind.js"></script>)
    )

    html = conn |> get(~p"/tasks/#{task.id}/design/cards") |> html_response(200)
    assert html =~ ~s(<script src="/design-kit/tailwind.js"></script>)
    refute html =~ "file://"
  end

  test "a page saved linking the CDNs is served exactly as saved", %{conn: conn, task: task, design_dir: dir} do
    page =
      ~s(<script src="https://cdn.jsdelivr.net/npm/@tailwindcss/browser@4"></script><link rel="stylesheet" href="https://unpkg.com/@phosphor-icons/web@2.1.1/src/regular/style.css"><h1>Cards</h1>)

    File.write!(Path.join(dir, "cards.html"), page)

    assert conn |> get(~p"/tasks/#{task.id}/design/cards") |> html_response(200) == page
  end

  test "a page asked for at an earlier version is served as it is now", %{conn: conn, task: task, design_dir: dir} do
    %{options: [%{html_version: before}]} = Pipeline.read_design(task)
    File.write!(Path.join(dir, "cards.html"), "<h1>Cards, without the links</h1>")

    conn = get(conn, ~p"/tasks/#{task.id}/design/cards?v=#{before}")

    assert html_response(conn, 200) == "<h1>Cards, without the links</h1>"
  end

  test "serves an option's screenshot", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/design/cards/screenshot")

    assert response(conn, 200) == "png bytes"
    assert response_content_type(conn, :png) =~ "image/png"
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
  end

  test "serves nothing the manifest does not name", %{conn: conn, task: task, design_dir: dir} do
    assert conn |> get(~p"/tasks/#{task.id}/design/stray") |> response(404)
    assert conn |> get(~p"/tasks/tsk_missing/design/cards") |> response(404)

    File.rm!(Path.join(dir, "cards.png"))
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
