defmodule RailWeb.Router do
  use RailWeb, :router

  import Oban.Web.Router

  alias RailWeb.Hooks.NavHook

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_root_layout, html: {RailWeb.Layouts, :root}
    plug RailWeb.UserAuth, :fetch_current_user
  end

  pipeline :require_authenticated_user do
    plug RailWeb.UserAuth, :require_authenticated_user
  end

  pipeline :require_admin_user do
    plug RailWeb.UserAuth, :require_authenticated_user
    plug RailWeb.UserAuth, :require_admin_user
  end

  pipeline :require_issues_tab do
    plug RailWeb.UserAuth, {:require_tab, :issues}
  end

  pipeline :require_triage_tab do
    plug RailWeb.UserAuth, {:require_tab, :triage}
  end

  pipeline :require_support_tab do
    plug RailWeb.UserAuth, {:require_tab, :support}
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :mcp_internal do
    plug :accepts, ["json"]
    plug RailWeb.Plugs.McpRunAuth
  end

  # No `accepts`: the MCP transport's event-stream GET asks for text/event-stream.
  pipeline :mcp do
    plug RailWeb.Plugs.OAuth
  end

  scope "/webhooks", RailWeb do
    pipe_through :api

    post "/github", GithubWebhookController, :handle
    post "/intercom", IntercomWebhookController, :handle
  end

  # Each sandbox's runner, which reaches Rail over this alone, and each host's rail-host. docs/sandbox-socket.md and
  # docs/sandbox-hosts.md.
  scope "/sandbox", RailWeb do
    get "/socket", SandboxSocketController, :connect
    get "/socket/host", SandboxSocketController, :host
    get "/socket/host/archive", SandboxSocketController, :archive
    get "/socket/host/ssh-ca", SandboxSocketController, :ssh_ca
  end

  # Before `/mcp`, whose forward would otherwise take it.
  scope "/mcp/internal", RailWeb do
    pipe_through :mcp_internal

    post "/", McpController, :handle
    get "/", McpController, :stream
  end

  scope "/mcp" do
    pipe_through :mcp

    forward "/", Anubis.Server.Transport.StreamableHTTP.Plug, server: RailWeb.Mcp.Server
  end

  scope "/.well-known", RailWeb do
    get "/oauth-authorization-server", WellKnownController, :oauth_authorization_server
    get "/oauth-protected-resource", WellKnownController, :oauth_protected_resource
    get "/oauth-protected-resource/mcp", WellKnownController, :oauth_protected_resource
  end

  scope "/oauth", RailWeb do
    pipe_through :api

    post "/token", OAuthAuthorizationController, :token
    post "/register", OAuthAuthorizationController, :register
  end

  scope "/oauth/mcp", RailWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :mcp_authorize, on_mount: [{RailWeb.UserAuth, :require_authenticated}] do
      live "/authorize", McpAuthorizeLive
    end
  end

  scope "/auth/slack", RailWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/", SlackAuthController, :request
    get "/callback", SlackAuthController, :callback
  end

  scope "/auth/intercom", RailWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/", IntercomAuthController, :request
    get "/callback", IntercomAuthController, :callback
  end

  scope "/auth/mcp", RailWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/callback", McpAuthController, :callback
    get "/:server_id", McpAuthController, :request
  end

  scope "/", RailWeb do
    pipe_through :browser

    get "/sign-in", SignInController, :index
  end

  scope "/auth", RailWeb do
    pipe_through :browser

    get "/logout", AuthController, :delete
    delete "/logout", AuthController, :delete
    get "/denied", AuthController, :denied
    get "/:provider", AuthController, :request
    get "/:provider/callback", AuthController, :callback
    post "/:provider/callback", AuthController, :callback
  end

  scope "/", RailWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/settings", SettingsRedirectController, :index
    get "/project-selection", ProjectSelectionController, :select

    live_session :require_authenticated_user,
      on_mount: [
        {RailWeb.UserAuth, :require_authenticated},
        NavHook
      ] do
      live "/", OverviewLive
      live "/issues", IssuesLive
      live "/issues/:id", IssueLive
      live "/initiatives", InitiativesLive
      live "/initiatives/:id", InitiativeLive
      live "/learnings", LearningsLive, :index
      live "/learnings/proposals/:id", LearningsLive, :proposal
      live "/learnings/:id", LearningsLive, :rule
      live "/sandboxes", SandboxesLive
      live "/support", SupportLive
      live "/support/:id", SupportLive
      live "/triage", TriageLive
      live "/triage/:id", TriageLive
      live "/testing", TestingLive
      live "/testing/:id", TestingLive
      live "/tasks/:id", TaskLive
      live "/settings/connected-accounts", Settings.ConnectedAccountsLive
      live "/settings/workflows", Settings.WorkflowsLive
    end

    live_session :require_admin_user,
      on_mount: [
        {RailWeb.UserAuth, :require_authenticated},
        {RailWeb.UserAuth, :require_admin},
        NavHook
      ] do
      live "/settings/projects", Settings.ProjectsLive
      live "/settings/slack-workspaces", Settings.SlackWorkspacesLive
      live "/settings/intercom-workspaces", Settings.IntercomWorkspacesLive
      live "/settings/users", Settings.UsersLive
      live "/settings/roles", Settings.RolesLive
      live "/settings/backends", Settings.BackendsLive
      live "/settings/mcp-servers", Settings.McpServersLive
      live "/settings/hosts", Settings.HostsLive
    end
  end

  scope "/", RailWeb do
    pipe_through [:browser, :require_authenticated_user, :require_issues_tab]

    get "/issues/:issue_id/assets/*path", IssueAssetController, :show
    get "/issues/:id/chat-images/:name", ChatImageController, :issue
    get "/tasks/:task_id/design/:key", DesignController, :show
    get "/tasks/:task_id/design/:key/screenshot", DesignController, :screenshot
    get "/tasks/:task_id/demo/video", DemoController, :video
    get "/tasks/:task_id/findings/:key/evidence/:index", EvidenceController, :show
    get "/tasks/:task_id/screens/:key", ScreenController, :show
    get "/tasks/:task_id/attachments/:name", AttachmentController, :show
    get "/tasks/:task_id/diff/:side", DiffImageController, :show
  end

  scope "/", RailWeb do
    pipe_through [:browser, :require_authenticated_user, :require_triage_tab]

    get "/triage/messages/:message_id/images/:file_id", TriageImageController, :show
    get "/triage/:id/chat-images/:name", ChatImageController, :triage
  end

  scope "/", RailWeb do
    pipe_through [:browser, :require_authenticated_user, :require_support_tab]

    get "/support/:id/chat-images/:name", ChatImageController, :support
  end

  scope "/" do
    pipe_through [:browser, :require_admin_user]

    oban_dashboard "/oban",
      on_mount: [
        {RailWeb.UserAuth, :require_authenticated},
        {RailWeb.UserAuth, :require_admin}
      ]
  end

  scope "/", RailWeb do
    pipe_through :browser

    get "/_health", HealthController, :health
  end

  if Application.compile_env(:rail, :dev_routes, false) do
    scope "/dev", RailWeb do
      pipe_through :browser

      get "/login", DevLoginController, :login
      get "/login/:email", DevLoginController, :login
    end
  end
end
