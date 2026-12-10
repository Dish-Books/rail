defmodule RailTest.TriageHelpers do
  @moduledoc """
  Arranges what every triage test stands on: a Slack workspace answered by
  `Req.Test`, a channel connected to a project, and events as Slack sends them.
  Everything persisted goes through the contexts' public APIs.
  """

  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Scope
  alias Rail.Users

  @doc """
  Answers Slack's read endpoints for the calling test. `chat.postMessage` is
  deliberately absent, so a post the test did not expect crashes it.

  Takes `:team_id`, `:channels` (`[{id, name}]`, also what `conversations.info` names), `:users` (`%{id => name}`),
  `:replies` (the messages `conversations.replies` returns) and `:files`
  (`%{path => {content_type, body}}`). A file path not in `:files` gets the HTML
  sign-in page Slack serves an app without `files:read`.
  """
  def stub_slack(opts \\ []) do
    team_id = Keyword.get(opts, :team_id, "T_TEST")
    channels = Keyword.get(opts, :channels, [])
    users = Keyword.get(opts, :users, %{})
    replies = Keyword.get(opts, :replies, [])
    files = Keyword.get(opts, :files, %{})

    Req.Test.stub(Rail.Slack, fn
      %{request_path: "/files-pri/" <> _file} = conn ->
        {content_type, body} = Map.get(files, conn.request_path, {"text/html", "<html>Sign in to Slack</html>"})
        conn |> Plug.Conn.put_resp_content_type(content_type, nil) |> Plug.Conn.send_resp(200, body)

      %{request_path: "/api/conversations.info"} = conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case List.keyfind(channels, conn.query_params["channel"], 0) do
          {id, name} -> Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => id, "name" => name}})
          nil -> Req.Test.json(conn, %{"ok" => false, "error" => "channel_not_found"})
        end

      conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        body =
          case conn.request_path do
            "/api/auth.test" ->
              %{"team_id" => team_id, "bot_id" => "B_RAIL", "user_id" => "U_RAIL"}

            "/api/conversations.list" ->
              %{"channels" => Enum.map(channels, fn {id, name} -> %{"id" => id, "name" => name} end)}

            "/api/users.info" ->
              user_id = conn.query_params["user"]
              %{"user" => %{"id" => user_id, "real_name" => Map.get(users, user_id, user_id)}}

            "/api/conversations.replies" ->
              %{"messages" => replies}

            "/api/chat.getPermalink" ->
              %{"permalink" => "https://slack.example/archives/#{conn.query_params["channel"]}/p1"}
          end

        Req.Test.json(conn, Map.put(body, "ok", true))
    end)

    :ok
  end

  @doc """
  Adds a Slack workspace and connects one channel of it to `project`. Returns
  `%{workspace: workspace, channel: channel}`. Takes `:bot_triage_enabled` for the
  channel's option to triage bot posts, and `:external` for one shared outside the team.
  """
  def connect_slack_channel(project, opts \\ []) do
    unique = System.unique_integer([:positive])
    team_id = "T#{unique}"
    channel_id = "C#{unique}"
    stub_slack(Keyword.merge([team_id: team_id, channels: [{channel_id, "rail-feedback"}]], opts))

    {:ok, workspace} =
      Projects.create_slack_workspace(Scope.for_system(), %{
        "name" => "Acme",
        "token" => "xoxb-bot",
        "app_token" => "xapp"
      })

    {:ok, _project} =
      Projects.update_project(Scope.for_system(), project, %{
        "slack_channels" => [
          %{
            "external_id" => channel_id,
            "name" => "rail-feedback",
            "slack_workspace_id" => workspace.id,
            "bot_triage_enabled" => Keyword.get(opts, :bot_triage_enabled, false),
            "external" => Keyword.get(opts, :external, false)
          }
        ]
      })

    {:ok, channel} = Projects.get_slack_channel(external_id: channel_id)

    %{workspace: workspace, channel: channel}
  end

  @doc """
  An Events API `message` payload in `channel`, as Slack delivers it.
  """
  def slack_message_event(channel, fields) do
    event =
      Map.merge(
        %{
          "type" => "message",
          "channel" => channel.external_id,
          "channel_type" => "channel",
          "user" => "U_PRIYA",
          "text" => "hello",
          "ts" => "1790000000.000100"
        },
        fields
      )

    %{"type" => "event_callback", "event" => event}
  end

  @doc """
  A project with a Triage role and no clone on disk: a test that reaches git stubs the `Rail.Git` calls it makes.
  Returns `%{project: project, role: role}`.
  """
  def triage_project(_opts \\ []) do
    Req.Test.stub(Rail.GitHub.Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    unique = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(Scope.for_system(), %{
        name: "Triage Project #{unique}",
        github_repo: "example/triage-#{unique}",
        github_installation_id: 1,
        default_branch: "main",
        key: "TRI#{unique}"
      })

    {:ok, role} =
      Roles.create_role(Scope.for_system(), project, %{
        stage: :triage,
        name: "Triage",
        model: "claude-opus-5-5",
        system_prompt: "You triage.",
        cli: :claude
      })

    %{project: project, role: role}
  end

  @doc """
  Runs a real pass on `thread` with the agent answering `result`, and returns
  the thread as `Rail.Triage.get_triage_thread/2` loads it.
  """
  def triage_with(thread, result) do
    Mimic.expect(Rail.Tools, :run_agent, fn _role, _argv, _opts ->
      thread
      |> Rail.Triage.Schemas.Thread.scratch_path()
      |> Path.join("result.json")
      |> File.write!(Jason.encode!(result))

      {:ok, ""}
    end)

    :ok = Rail.Triage.triage_thread(thread)
    {:ok, thread} = Rail.Triage.get_triage_thread(Scope.for_system(), thread.id)
    thread
  end

  @doc """
  A bug item as an agent writes one, with an issue drafted.
  """
  def triage_bug(overrides \\ %{}) do
    Map.merge(
      %{
        "key" => "stuck-at-design",
        "kind" => "bug",
        "title" => "Approved tasks stuck at Design",
        "verdict" => "confirmed",
        "summary" => "enter_stage writes the stage, then the role lookup raises.",
        "evidence" => [%{"file" => "lib/enter_stage.ex", "lines" => "42", "excerpt" => "Roles.get_role", "holds" => true}],
        "assumptions" => [%{"text" => "Billing is the BILL project."}],
        "issue_note" => "No existing issue covers this.",
        "issue" => %{"title" => "Approve leaves tasks at Design", "description" => "Root cause.", "priority" => "high"}
      },
      overrides
    )
  end

  @doc """
  A whole result as an agent writes one: `items`, with the thread's reply and the agent's chat answer.
  """
  def triage_result(items, overrides \\ %{}) do
    Map.merge(
      %{
        "title" => "Approved tasks stuck at Design",
        "message" => "One bug, confirmed. I drafted a ticket and a reply.",
        "reply" => "Thanks Priya, we reproduced this and filed it.",
        "messages" => [],
        "items" => items
      },
      overrides
    )
  end

  @doc """
  A user who linked Slack in the workspace `team_id`.
  """
  def slack_user(team_id, name \\ "Michael") do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "slack_#{unique}",
        login: "slack_#{unique}",
        name: name,
        email: "slack_#{unique}@example.com"
      })

    {:ok, user} =
      Users.update_user(Scope.for_system(), user, %{
        slack_user_id: "U_#{unique}",
        slack_team_id: team_id,
        slack_name: name,
        slack_access_token: "xoxp-#{unique}"
      })

    user
  end

  @spreadsheetml ~s(xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main")
  @relationships ~s(xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships")

  @doc """
  Zips `parts`, `[{path, xml}]`, into the bytes of an .xlsx file.
  """
  def xlsx_zip(parts) do
    files = Enum.map(parts, fn {name, xml} -> {String.to_charlist(name), xml} end)
    {:ok, {_name, body}} = :zip.create(~c"book.xlsx", files, [:memory])
    body
  end

  @doc """
  The bytes of an .xlsx workbook of `sheets`, `[{name, worksheet_xml}]`, in order. Takes `:shared` and `:styles`
  for those parts, `:workbook_pr` for markup inside the workbook, and `:absolute` to name sheets from the root.
  """
  def xlsx_workbook(sheets, opts \\ []) do
    numbered = Enum.with_index(sheets, 1)

    listed =
      Enum.map_join(numbered, fn {{name, _xml}, n} -> ~s(<sheet name="#{name}" sheetId="#{n}" r:id="rId#{n}"/>) end)

    targets =
      Enum.map_join(numbered, fn {_sheet, n} ->
        target = if opts[:absolute], do: "/xl/worksheets/sheet#{n}.xml", else: "worksheets/sheet#{n}.xml"
        ~s(<Relationship Id="rId#{n}" Type="worksheet" Target="#{target}"/>)
      end)

    xlsx_zip(
      [
        {"xl/workbook.xml",
         ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook #{@spreadsheetml} #{@relationships}>) <>
           ~s(#{opts[:workbook_pr]}<sheets>#{listed}</sheets></workbook>)},
        {"xl/_rels/workbook.xml.rels", ~s(<Relationships>#{targets}</Relationships>)}
      ] ++
        Enum.map(numbered, fn {{_name, xml}, n} -> {"xl/worksheets/sheet#{n}.xml", xml} end) ++
        for({part, xml} <- [sharedStrings: opts[:shared], styles: opts[:styles]], xml, do: {"xl/#{part}.xml", xml})
    )
  end

  @doc """
  A worksheet's XML around `rows`, the markup inside its `sheetData`.
  """
  def xlsx_sheet(rows), do: ~s(<worksheet #{@spreadsheetml}><sheetData>#{rows}</sheetData></worksheet>)
end
