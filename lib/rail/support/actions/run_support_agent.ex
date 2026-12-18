defmodule Rail.Support.Actions.RunSupportAgent do
  @moduledoc """
  Runs the support agent once on a conversation: it reads the conversation, the draft and the chat
  against the project's code and tickets, and writes one result file that replaces the draft.
  """

  import Ecto.Query
  import Rail.Support.Utils.MirrorIntercomConversation
  import Rail.Support.Utils.RequestSupportDraft

  alias Rail.ChatImages
  alias Rail.Intercom
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Mcp
  alias Rail.Mcp.RunContext
  alias Rail.Pipeline
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Support.Schemas.ChatMessage
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.Item
  alias Rail.Support.Schemas.Message
  alias Rail.Tools

  @stale_after_minutes 45
  @timeout to_timeout(minute: 30)
  @compared [:title, :kind, :verdict, :issue_title, :issue_description, :issue_priority, :issue_estimate]

  @doc """
  Returns `:ok`, without a pass when no draft is asked for, or `{:snooze, seconds}` when another pass holds
  the conversation, an MCP server did not answer, or every account is used up. A failed pass keeps the draft.
  """
  def run_support_agent(%Conversation{id: id}) do
    {token, hash} = Mcp.issue_run_token()
    started_at = DateTime.utc_now()
    stale = DateTime.shift(started_at, minute: -@stale_after_minutes)

    {claimed, _rows} =
      Repo.update_all(
        from(c in Conversation,
          where:
            c.id == ^id and not is_nil(c.drafting_since) and
              (is_nil(c.agent_started_at) or c.agent_started_at < ^stale)
        ),
        set: [agent_started_at: started_at, mcp_token_hash: hash]
      )

    cond do
      claimed == 1 -> run(Repo.get!(Conversation, id), token, started_at)
      Repo.exists?(from c in Conversation, where: c.id == ^id and not is_nil(c.drafting_since)) -> {:snooze, 30}
      true -> :ok
    end
  end

  defp run(%Conversation{} = conversation, token, started_at) do
    conversation = load(conversation)

    outcome =
      try do
        conversation |> refresh() |> pass(token)
      rescue
        exception ->
          finish(conversation, {:error, "The agent's pass crashed: #{Exception.message(exception)}"}, started_at)
          reraise exception, __STACKTRACE__
      end

    finish(conversation, outcome, started_at)

    case outcome do
      {:error, {:waiting_for_usage, resets_at}} -> {:snooze, max(DateTime.diff(resets_at, DateTime.utc_now()), 30)}
      {:error, {:mcp_unreachable, _names}} -> {:snooze, 30}
      _ran_or_failed -> :ok
    end
  end

  defp pass(conversation, token) do
    with {:ok, role} <- role(conversation),
         :ok <- check_tools(conversation, role),
         :ok <- write_files(conversation),
         checkout = Rail.k8s().seed_checkout,
         {:ok, _output} <- agent(conversation, role, checkout, token),
         {:ok, result} <- read_result(conversation) do
      apply_result(conversation, result)
    end
  end

  defp refresh(%Conversation{id: id, intercom_workspace: workspace, external_id: external_id} = conversation) do
    with true <- Enum.any?(conversation.messages, &(&1.attachments != [])),
         {:ok, %{"updated_at" => updated_at} = payload} when is_integer(updated_at) <-
           Intercom.get_conversation(workspace, external_id) do
      {:ok, _mirrored} = mirror_intercom_conversation(workspace, Map.put(payload, "id", external_id), [])
      load(Repo.get!(Conversation, id))
    else
      _nothing_to_download_or_unreachable -> conversation
    end
  end

  defp load(conversation) do
    Repo.preload(conversation, [
      :intercom_workspace,
      :created_issues,
      forwarded_threads: [items: [:created_issue, :existing_issue]],
      project: :triage_user,
      messages: from(m in Message, order_by: [asc: m.posted_at, asc: m.id]),
      items: from(i in Item, order_by: [asc: i.position, asc: i.id], preload: :existing_issue),
      chat_messages: from(c in ChatMessage, order_by: [asc: c.inserted_at, asc: c.id], preload: :user),
      learning_proposals: from(p in LearningProposal, order_by: [asc: p.inserted_at, asc: p.id], preload: :learning)
    ])
  end

  defp role(%Conversation{project_id: project_id}) do
    case Roles.get_role(project_id: project_id, stage: :triage) do
      {:ok, role} -> {:ok, role}
      {:error, :role_not_found} -> {:error, "This project has no Triage role, which the support agent runs on."}
    end
  end

  defp check_tools(%Conversation{project: project}, role) do
    case Mcp.check_run_tools(%RunContext{role: role, user: project.triage_user}) do
      :ok ->
        :ok

      {:error, {:mcp_unreachable, _names}} = unreachable ->
        unreachable

      {:error, {:mcp_reconnect, names}} ->
        {:error,
         "#{Enum.join(names, ", ")} needs reconnecting for the project's triage user under Settings → Connected accounts."}
    end
  end

  defp write_files(%Conversation{} = conversation) do
    dir = Conversation.scratch_path(conversation)
    files_dir = Path.join(dir, "files")
    File.rm_rf!(files_dir)
    File.mkdir_p!(files_dir)
    File.rm(Path.join(dir, "result.json"))

    File.write!(Path.join(dir, "conversation.md"), conversation_file(conversation, files_dir))
    File.write!(Path.join(dir, "draft.json"), Jason.encode!(draft(conversation), pretty: true))
    File.write!(Path.join(dir, "chat.md"), chat_file(conversation))
    ChatImages.write_folder(:support, conversation.id, dir, Enum.flat_map(conversation.chat_messages, & &1.images))
  end

  defp agent(%Conversation{} = conversation, role, checkout, token) do
    args =
      Tools.build_args(
        prompt: Pipeline.build_prompt(context_snippet: brief(conversation, role)),
        model: role.model,
        reasoning_effort: to_string(role.reasoning_effort || :high),
        system_prompt: role.system_prompt,
        work_dir: checkout
      )

    Tools.run_agent(role, args,
      env: %{"RAIL_MCP_TOKEN" => token},
      cd: checkout,
      mounts: [Conversation.scratch_path(conversation)],
      result_path: Path.join(Conversation.scratch_path(conversation), "result.json"),
      timeout: @timeout
    )
  end

  defp read_result(conversation) do
    with {:ok, body} <- File.read(Path.join(Conversation.scratch_path(conversation), "result.json")),
         {:ok, %{"reply" => reply, "message" => message, "items" => items} = result}
         when is_binary(message) and is_list(items) and (is_binary(reply) or is_nil(reply)) <- Jason.decode(body) do
      rules = if is_list(result["rules"]), do: Enum.filter(result["rules"], &is_map/1), else: []
      {:ok, Map.put(result, "rules", rules)}
    else
      _unreadable -> {:error, "The agent finished without writing a result Rail could read."}
    end
  end

  defp apply_result(%Conversation{} = conversation, %{"items" => items} = result) do
    issues = existing_issues(conversation.project, items)

    Repo.transaction(fn ->
      current = Repo.one!(from c in Conversation, where: c.id == ^conversation.id, lock: "FOR UPDATE")
      current_items = Repo.all(from i in Item, where: i.conversation_id == ^conversation.id)
      closed = for item <- current_items, is_struct(item.forwarded_at, DateTime), do: item.key
      before = Map.new(current_items, &{&1.key, &1})

      reply =
        cond do
          is_struct(current.reply_posted_at, DateTime) -> current.reply_text
          is_struct(conversation.reply_posted_at, DateTime) -> nil
          true -> result["reply"]
        end

      kept =
        for {attrs, position} <- Enum.with_index(items, 1), is_map(attrs), attrs["key"] not in closed do
          (Map.get(before, attrs["key"]) || %Item{conversation_id: conversation.id})
          |> Item.agent_changeset(item_attrs(attrs, position, Map.get(issues, attrs["existing_issue"])))
          |> Repo.insert_or_update()
          |> case do
            {:ok, item} ->
              item

            {:error, %Ecto.Changeset{errors: errors}} ->
              Repo.rollback(
                "The agent listed an item Rail could not save: item #{inspect(attrs["key"])}: #{fields(errors)}."
              )
          end
        end

      kept_keys = Enum.map(kept, & &1.key)

      Repo.delete_all(
        from i in Item,
          where: i.conversation_id == ^conversation.id and is_nil(i.forwarded_at) and i.key not in ^kept_keys
      )

      title = if is_binary(result["title"]), do: result["title"]

      current
      |> Ecto.Changeset.change(reply_text: reply, title: current.title || title)
      |> Repo.update!()

      answer(current, result, reply, before, kept)
    end)
  end

  defp answer(%Conversation{} = current, result, reply, before, kept) do
    line =
      Repo.insert!(%ChatMessage{
        conversation_id: current.id,
        author: :agent,
        text: String.slice(result["message"], 0, 4000)
      })

    rules =
      case Learnings.save_support_proposals(current, line, result["rules"]) do
        {:ok, rules} ->
          rules

        {:error, {key, %Ecto.Changeset{errors: errors}}} ->
          Repo.rollback("The agent proposed a rule Rail could not save: rule #{inspect(key)}: #{fields(errors)}.")
      end

    line |> Ecto.Changeset.change(changes: calculate_changes(current, reply, before, kept, rules)) |> Repo.update!()
  end

  defp fields([]), do: "has evidence or assumptions Rail could not read"

  defp fields(errors),
    do:
      Enum.map_join(errors, ", ", fn {field, {message, _opts}} ->
        "#{String.replace(to_string(field), "_", " ")} #{message}"
      end)

  defp existing_issues(%Project{} = project, items) do
    for identifier <- items |> Enum.map(&(is_map(&1) && &1["existing_issue"])) |> Enum.filter(&is_binary/1) |> Enum.uniq(),
        {:ok, %Issue{id: id}} <- [Issues.get_project_issue(project, identifier)],
        into: %{},
        do: {identifier, id}
  end

  defp item_attrs(attrs, position, issue_id) do
    issue = if is_map(attrs["issue"]), do: attrs["issue"], else: %{}

    %{
      key: attrs["key"],
      position: position,
      kind: attrs["kind"],
      title: attrs["title"],
      verdict: attrs["verdict"],
      summary: attrs["summary"],
      evidence: List.wrap(attrs["evidence"]),
      assumptions: List.wrap(attrs["assumptions"]),
      existing_issue_id: issue_id,
      issue_title: issue["title"],
      issue_description: issue["description"],
      issue_priority: issue["priority"],
      issue_estimate: issue["estimate"]
    }
  end

  defp calculate_changes(%Conversation{reply_text: old_reply}, new_reply, before, kept, rules) do
    edited_reply = if is_binary(old_reply) and old_reply != new_reply, do: "Edited the reply"

    items =
      for item <- kept do
        previous = Map.get(before, item.key)

        cond do
          is_nil(previous) -> "Added item #{item.position}"
          Map.take(item, @compared) != Map.take(previous, @compared) -> "Edited item #{item.position}"
          true -> nil
        end
      end

    ruled = [
      if(rules.added != [], do: "Proposed #{count_rules(rules.added)}"),
      if(rules.edited != [], do: "Edited #{count_rules(rules.edited)}"),
      if(rules.dropped != [], do: "Dropped #{count_rules(rules.dropped)}")
    ]

    case Enum.reject([edited_reply | items] ++ ruled, &is_nil/1) do
      [] -> nil
      changes -> Enum.join(changes, " · ")
    end
  end

  defp count_rules([_one]), do: "a rule"
  defp count_rules(rules), do: "#{length(rules)} rules"

  defp finish(%Conversation{id: id} = conversation, outcome, started_at) do
    retrying =
      match?({:error, {:waiting_for_usage, _resets_at}}, outcome) or match?({:error, {:mcp_unreachable, _names}}, outcome)

    error =
      case outcome do
        {:ok, %ChatMessage{}} -> nil
        {:error, _reason} when retrying -> nil
        {:error, reason} -> error_message(reason)
      end

    Repo.update_all(from(c in Conversation, where: c.id == ^id),
      set:
        [agent_started_at: nil, mcp_token_hash: nil, agent_error: error] ++
          if(retrying, do: [], else: [drafting_since: nil, drafted_at: started_at])
    )

    if is_nil(error) and not retrying and arrived?(conversation, started_at),
      do: {:ok, _conversation} = request_support_draft(conversation)

    Phoenix.PubSub.broadcast(Rail.PubSub, "support", {:support_changed, id})
  end

  defp arrived?(%Conversation{id: id} = conversation, started_at) do
    finished_at_start =
      for %Issue{} = issue <- Conversation.calculate_issues(conversation),
          Issue.finished_state?(issue.state),
          do: issue.id

    now = Conversation |> Repo.get!(id) |> Repo.preload(Conversation.issue_preloads())

    Repo.exists?(
      from m in ChatMessage, where: m.conversation_id == ^id and m.author == :person and m.inserted_at > ^started_at
    ) or
      Repo.exists?(
        from m in Message, where: m.conversation_id == ^id and m.kind == :customer and m.inserted_at > ^started_at
      ) or
      (is_struct(conversation.reply_posted_at, DateTime) and is_nil(now.reply_posted_at)) or
      Enum.any?(
        Conversation.calculate_issues(now),
        &(Issue.finished_state?(&1.state) and &1.id not in finished_at_start)
      )
  end

  defp error_message({:exit, code, output}) do
    case Tools.agent_failure_reason(output) do
      reason when is_binary(reason) -> "The agent exited with code #{code}: #{reason}"
      nil -> "The agent exited with code #{code}."
    end
  end

  defp error_message(:timeout), do: "The agent was still running after 30 minutes, so it was stopped."
  defp error_message(:dispatch_disabled), do: "Dispatch is switched off, so the agent did not run."

  defp error_message(:backend_signed_out),
    do:
      "The Triage role's backend is signed out, so the agent did not run. Sign it in under Settings → Backends, then try again."

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason), do: "The agent failed: #{inspect(reason)}"

  defp draft(%Conversation{} = conversation) do
    finished = conversation |> Conversation.calculate_finished_issues() |> MapSet.new(& &1.id)

    %{
      reply: conversation.reply_text,
      reply_posted: is_struct(conversation.reply_posted_at, DateTime),
      items:
        Enum.map(conversation.items, fn %Item{} = item ->
          %{
            key: item.key,
            state: item_state(item),
            kind: item.kind,
            title: item.title,
            verdict: item.verdict,
            summary: item.summary,
            existing_issue: item.existing_issue && item.existing_issue.identifier,
            issue: %{
              title: item.issue_title,
              description: item.issue_description,
              priority: item.issue_priority,
              estimate: item.issue_estimate
            }
          }
        end),
      rules:
        Enum.map(conversation.learning_proposals, fn %LearningProposal{} = proposal ->
          %{
            key: proposal.support_key,
            state: rule_state(proposal),
            title: proposal.title,
            rule: proposal.learning.rule,
            why: proposal.learning.why,
            kind: proposal.learning.kind
          }
        end),
      tickets:
        Enum.map(Conversation.calculate_issues(conversation), fn %Issue{} = issue ->
          %{
            identifier: issue.identifier,
            title: issue.title,
            status: Issue.state_label(issue.state),
            finished_since_last_reply: MapSet.member?(finished, issue.id)
          }
        end)
    }
  end

  defp rule_state(%LearningProposal{status: :pending}), do: "undecided"
  defp rule_state(%LearningProposal{status: status}), do: "#{status} by the teammate, closed to this pass"

  defp item_state(%Item{forwarded_at: %DateTime{}}), do: "forwarded, closed to this pass"
  defp item_state(%Item{existing_issue: %Issue{identifier: identifier}}), do: "tracked in #{identifier}"
  defp item_state(%Item{}), do: "to forward"

  defp conversation_file(%Conversation{} = conversation, files_dir) do
    lines =
      Enum.map(conversation.messages, fn %Message{} = message ->
        attached =
          message.attachments
          |> Enum.with_index(1)
          |> Enum.map(&attachment_line(&1, message, conversation, files_dir))

        body = [message.text, Enum.join(attached, "\n")] |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")
        "### #{message.author_name} (#{who(message.kind)}) · #{DateTime.to_iso8601(message.posted_at)}\n\n#{body}\n"
      end)

    "# Intercom conversation with #{conversation.customer_name || "a customer"}\n\n" <> Enum.join(lines, "\n")
  end

  defp attachment_line({file, n}, %Message{} = message, %Conversation{} = conversation, files_dir) do
    case Intercom.download_file(conversation.intercom_workspace, file.url) do
      {:ok, body} when is_binary(body) ->
        path = Path.join(files_dir, "#{message.external_id}-#{n}-#{Path.basename(file.name || "file")}")
        File.write!(path, body)
        "Attached: #{path} (#{file.name})"

      _unreadable ->
        "Attached, but Rail could not download it: #{file.name}"
    end
  end

  defp who(:customer), do: "customer"
  defp who(:teammate), do: "teammate"
  defp who(:bot), do: "bot"
  defp who(:note), do: "internal note, the customer never saw it"

  defp chat_file(%Conversation{chat_messages: []}), do: "No chat yet. Draft the reply and the forward list.\n"

  defp chat_file(%Conversation{chat_messages: lines} = conversation) do
    Enum.map_join(lines, "\n", fn
      %ChatMessage{author: :person, user: user} = line ->
        "### #{person(user)}\n\n#{ChatImages.calculate_body(Conversation.scratch_path(conversation), line.text, line.images)}\n"

      %ChatMessage{author: :agent, text: text} ->
        "### You\n\n#{text}\n"
    end)
  end

  defp person(%{name: name}) when is_binary(name) and name != "", do: name
  defp person(%{login: login}) when is_binary(login), do: login
  defp person(_gone), do: "Support"

  defp brief(%Conversation{} = conversation, role) do
    dir = Conversation.scratch_path(conversation)

    String.trim("""
    You are helping a support teammate answer a customer in Intercom. Read #{Path.join(dir, "conversation.md")}: every message, with who wrote it. Files the customer attached are listed under their message with their paths; open every one before you judge the message. Your working directory is a checkout of #{conversation.project.name}'s default branch.

    Read #{Path.join(dir, "draft.json")}, the draft as it stands, with any edits the teammate made to the reply, and #{Path.join(dir, "chat.md")}, your chat with them so far, with the path of every picture they attached under their message: open every one. When the chat ends with a message from them, do what it asks: change only what it asks, keep every verdict as it is unless it asks you to revisit one, and answer it. With no chat yet, draft the reply and the list from the conversation.

    You are reading the code, not changing it: write no code and no files outside #{dir}, and never run a git command that writes. Use any MCP tools you were offered for evidence only; never post, reply, create or change anything with them.

    #{search(conversation)}
    #{rules(conversation, role)}
    Hand your result in last: call `submit_result` with this object as `result`:

    {
      "title": "one line naming what the conversation is about",
      "message": "what you tell the teammate in the chat",
      "reply": "the reply to the customer, or null",
      "items": [
        {
          "key": "short-stable-slug",
          "kind": "bug",
          "title": "one line naming the bug or the request",
          "verdict": "confirmed",
          "summary": "the root cause, or how much of the request exists today",
          "evidence": [{"file": "lib/path/to/file.ex", "lines": "42-45", "excerpt": "the line that shows it", "holds": true}],
          "assumptions": [{"text": "what you took as given without checking", "corrected": false}],
          "existing_issue": null,
          "issue": {"title": "the behavior the product should have, once the issue is done", "description": "the problem, its cause and its evidence", "priority": "medium", "estimate": 2}
        }
      ],
      "rules": [
        {"key": "short-stable-slug", "title": "one line naming the rule", "rule": "the rule, as an instruction", "why": "why it holds", "kind": "product"}
      ]
    }

    - The reply goes to the customer, outside the team, posted under the teammate's name. Write it in their voice, plainly.
    - The reply continues the conversation. Once a teammate has written to the customer in conversation.md, it opens with no greeting or introduction, answers only what the customer wrote since the teammate's last message, and repeats nothing an earlier reply already said.
    - When draft.json has `reply_posted` true, the customer already has that reply. Return it unchanged as `reply`, change only the list, and tell the teammate in `message` that a new reply needs a new message from the customer.
    - When the customer asks how to do something the product already does, the reply gives the steps, in the words the product's screens use.
    - For anything going to the team, the reply says in general terms that it has been passed on to the dev team. Never promise a fix, a release or a date, and never name a ticket or its identifier.
    - `message` is for the teammate, in two to five short sentences: what you found and what you changed. For every item that already has a ticket, name the ticket's identifier, its title and its current status.
    - draft.json's `tickets` are the tickets this conversation's requests went to, with their status. When one has `finished_since_last_reply` true, the reply tells the customer, in general terms, what became of what they reported: fixed when its status is Done, not going to be done for now when it is Canceled. When the customer has not written since the teammate's last message, that is all the reply says, and it is the one reply that answers no new message. Never name a ticket or its identifier, and say nothing about tickets that are not finished.
    - `items` is every bug and request the conversation raises that the product team should see, each under the same `key` across passes. Items draft.json marks forwarded are closed: never restate them, and anything new about one is a new item with a new key.
    - `kind` is `bug` or `feature_request`. A bug's `verdict` is `confirmed`, `not_reproduced` or `already_fixed`; a request's is `built`, `partly_built` or `not_built`.
    - `existing_issue` is the identifier of the ticket that already covers the item, or null. When one does, leave `issue` null: it is never forwarded.
    - Every item you list goes to the dev team, who decide on it. Drop an item only when the teammate asks you to in the chat.
    - An issue's `title` states the behavior the product should have, as a sentence that is true once the issue is done, never the fault. `priority` is `urgent`, `high`, `medium` or `low`; `estimate` is 1, 2, 3, 5 or 8, or null.
    - Never propose a fix, a design or a plan, anywhere.
    - `rules` is what the teammate taught you in the chat that a later pass, on another conversation, would get wrong again: a fact about the product, how a feature works, or how replies should read. Write each as one instruction an agent can follow without having seen this conversation, with why it holds. A message that only changes this draft, such as "make it shorter" or "drop item 2", teaches no rule.
    - Keep every rule draft.json marks "undecided" under its key, as it is. A rule the teammate approved or rejected is closed: never restate it. When they rejected one and say what to propose instead, propose that under a new key.
    - A rule's `kind` is product, convention, decision or environment. The teammate approves each rule before any agent is given it, so propose only what they said, never a rule of your own.

    #{Learning.writing_guide()}
    """)
  end

  defp search(%Conversation{}),
    do:
      "Before you draft any issue, search this project's tickets for one that already covers the item with `search_issues`, which matches by meaning and includes finished tickets. " <>
        "Search at least twice, in the customer's words and then in the names you found in the code. Open a likely match with `get_issue` and read its status before you cite it."

  defp rules(%Conversation{messages: messages}, role) do
    case Learnings.retrieve_learnings(role, [Enum.map_join(messages, "\n\n", & &1.text)]) do
      [] ->
        ""

      rules ->
        lines =
          Enum.map_join(rules, "\n", fn %Learning{} = rule -> "- #{Learning.kind_label(rule.kind)}: #{rule.rule}" end)

        "\nWhat this project has learned, from people's corrections and decisions. Read a report against these before you call it a bug.\n\n#{lines}\n"
    end
  end
end
