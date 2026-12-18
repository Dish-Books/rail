defmodule Rail.Pipeline.Actions.ListComments do
  @moduledoc """
  Every comment a reader sees on a task, of every kind, as one list: messages people typed to an agent and comments
  on the ticket, design, plans, diff, screens and findings. Another person's unsent comments are never read.
  """

  import Ecto.Query

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.CommentRead
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.RunEvent
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Users

  @sender ~r/\A\[human:([^\]\s]+)\] ?/
  @pick ~r/\AI picked [^\n]+ \([a-z0-9-]+\)\.\z/

  @doc """
  Returns `%{kind:, id:, at:, user:, comment:, unread:}` for each comment on `task` the scope user sees, oldest first.
  `unread` is true for another person's comment the reader has not marked read, and a message's `user` is nil once gone.
  """
  def list_comments(%Scope{user: %{id: user_id}} = scope, %Task{id: task_id} = task) do
    read =
      from(r in CommentRead, where: r.task_id == ^task_id and r.user_id == ^user_id, select: r.comment_id)
      |> Repo.all()
      |> MapSet.new()

    entries =
      Enum.map(Pipeline.list_diff_comments(scope, task), &entry(:diff, &1)) ++
        Enum.map(Pipeline.list_plan_comments(scope, task, sent: true), &entry(:plan, &1)) ++
        Enum.map(Pipeline.list_screen_comments(scope, task, sent: true), &entry(:screen, &1)) ++
        Enum.map(Pipeline.list_finding_comments(scope, task, sent: true), &entry(:finding, &1)) ++
        messages(scope, task)

    entries
    |> Enum.map(&Map.put(&1, :unread, not match?(%{id: ^user_id}, &1.user) and not MapSet.member?(read, &1.id)))
    |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.id})
  end

  defp entry(kind, comment),
    do: %{kind: kind, id: comment.id, at: comment.inserted_at, user: comment.user, comment: comment}

  defp messages(scope, %Task{id: task_id} = task) do
    lines =
      Repo.all(
        from e in RunEvent,
          join: r in Run,
          on: r.id == e.run_id,
          join: role in assoc(r, :role),
          where: r.task_id == ^task_id and like(e.line, "[human%"),
          where: fragment("? ~ ?", e.line, "^\\[human:[^]\\s]+\\]"),
          order_by: [asc: e.run_id, asc: e.seq],
          select: {e, role}
      )

    grouped = Enum.chunk_by(lines, fn {event, _role} -> {event.run_id, event.inserted_at, sender(event.line)} end)
    questions = if grouped == [], do: [], else: Pipeline.list_questions(task)
    ids = grouped |> Enum.map(fn [{event, _role} | _rest] -> sender(event.line) end) |> Enum.uniq()
    users = if ids == [], do: %{}, else: scope |> Users.list_users_by_ids(ids) |> Map.new(&{&1.id, &1})

    for [{first, role} | _rest] = message <- grouped,
        body = Enum.map_join(message, "\n", fn {event, _role} -> Regex.replace(@sender, event.line, "") end),
        PlanComment.parse_message(body) == nil and Question.parse_answers_message(body, questions) == nil,
        not Regex.match?(@pick, String.trim(body)) do
      %{
        kind: :message,
        id: first.id,
        at: first.inserted_at,
        user: users[sender(first.line)],
        comment: %{body: String.trim(body), role: role, run_id: first.run_id}
      }
    end
  end

  defp sender(line), do: @sender |> Regex.run(line) |> Enum.at(1)
end
