defmodule Rail.Users do
  @moduledoc false

  use Rail.PermissionsDecorator
  use Rail.TracingDecorator

  alias Rail.Users.Actions

  @decorate_all span(except: [:can?])

  defdelegate register_oauth_user(attrs), to: Actions.RegisterOAuthUser
  defdelegate sign_in_oauth_user(auth), to: Actions.SignInOAuthUser
  defdelegate sign_in_access_user(assertion), to: Actions.SignInAccessUser
  defdelegate verify_sandbox_access(assertion), to: Actions.VerifySandboxAccess
  defdelegate get_user_by_session_token(token), to: Actions.GetUserBySessionToken
  defdelegate generate_user_session_token(user), to: Actions.GenerateUserSessionToken
  defdelegate delete_user_session_token(token), to: Actions.DeleteUserSessionToken

  @decorate can?(resource: :users, action: :list)
  defdelegate list_users(scope), to: Actions.ListUsers

  defdelegate get_user(by), to: Actions.GetUser
  defdelegate list_users_by_ids(scope, ids), to: Actions.ListUsersByIds
  defdelegate list_users_by_logins(logins), to: Actions.ListUsersByLogins
  defdelegate list_assignable_users(opts \\ []), to: Actions.ListAssignableUsers
  defdelegate list_tech_leads(project_id), to: Actions.ListTechLeads

  @decorate can?(resource: :users, action: :manage)
  defdelegate update_user(scope, user, attrs), to: Actions.UpdateUser

  @decorate can?(resource: :users, action: :manage)
  defdelegate remove_user(scope, user_id), to: Actions.RemoveUser

  @decorate can?(resource: :users, action: :list)
  defdelegate list_invites(scope), to: Actions.ListInvites

  @decorate can?(resource: :users, action: :manage)
  defdelegate invite_user(scope, attrs), to: Actions.InviteUser

  @decorate can?(resource: :users, action: :manage)
  defdelegate revoke_invite(scope, invite_id), to: Actions.RevokeInvite

  defdelegate create_signing_key(scope), to: Actions.CreateSigningKey
  defdelegate delete_signing_key(scope), to: Actions.DeleteSigningKey

  defdelegate github_token(scope), to: Actions.GitHubToken
  defdelegate link_github(scope, auth), to: Actions.LinkGitHub
  defdelegate unlink_github(scope), to: Actions.UnlinkGitHub

  defdelegate slack_token(scope), to: Actions.SlackToken
  defdelegate link_slack(scope, code), to: Actions.LinkSlack
  defdelegate unlink_slack(scope), to: Actions.UnlinkSlack
  defdelegate link_intercom(scope, workspace, code), to: Actions.LinkIntercom
  defdelegate unlink_intercom(scope), to: Actions.UnlinkIntercom
  defdelegate set_slack_notifications(scope, kind, on?), to: Actions.SetSlackNotifications
  defdelegate set_issues_filters(scope, filters), to: Actions.SetIssuesFilters

  defdelegate can?(scope, action), to: Actions.Can
  defdelegate can?(scope, resource, action), to: Actions.Can
end
