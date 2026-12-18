defmodule Rail.Pipeline.Actions.SavePlan do
  @moduledoc """
  Saves what the Plan agent has of a task's initial plan onto its round: the ticket, the implementation plan and
  the design option the plan is written for, where `read_plan/1` reads them. A part left out stays as the last save left it, so the ticket can be
  saved before the plan exists. The task's first accepted save starts round 1.
  """

  import Ecto.Changeset
  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.WriteDocumentVersion

  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.ImplementationPlan
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @ticket ["title", "description", "priority", "estimate"]
  @ticket_fields [:title, :description, :priority, :estimate]

  @doc """
  Saves `attrs` on `task`'s round: the ticket's `title`, `description`, `priority` and `estimate`, the `plan`, the
  `design` option key the plan is written for, and `record_demo`, whether the round should end with a demo. A
  priority or estimate never saved is the issue's.
  Returns `{:ok, round}`, `{:error, :round_approved}` once the plan is approved, `{:error, {:step_off, step}}` for
  a part whose step the task's workflow turned off, or `{:error, changeset}`.
  """
  def save_plan(%Task{} = task, attrs) when is_map(attrs) do
    %Task{issue: %Issue{} = issue} = task = Repo.preload(task, :issue)

    given =
      attrs
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.new(fn {field, value} -> {to_string(field), value} end)

    round = Pipeline.read_plan(task) || %Round{task_id: task.id, number: 1}

    with :ok <- check_steps(issue, given),
         %Round{approved_at: nil} <- round,
         {:ok, design} <- design(task, given),
         ticket = Map.merge(kept(round, issue), Map.take(given, @ticket)),
         attrs =
           given |> Map.take(["plan", "record_demo"]) |> Map.put("ticket", ticket) |> Map.merge(design),
         {:ok, saved} <- save(task, round, round |> Round.plan_changeset(attrs) |> check_rules(task)) do
      Pipeline.broadcast_output_saved(task)
      broadcast_pipeline_changed(task)
      {:ok, saved}
    else
      %Round{approved_at: %DateTime{}} -> {:error, :round_approved}
      {:error, {:step_off, step}} -> {:error, {:step_off, step}}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp save(%Task{} = task, %Round{} = round, changeset) do
    Repo.transaction(fn ->
      case Repo.insert_or_update(changeset) do
        {:ok, saved} ->
          ticket = ticket_fields(saved.ticket)
          :ok = write_document_version(task, ticket_fields(round.ticket), ticket, %{target: :ticket, fields: ticket})
          :ok = write_document_version(task, round.plan, saved.plan, %{target: :plan, text: saved.plan})
          saved

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp ticket_fields(nil), do: nil
  defp ticket_fields(%Round.Ticket{} = ticket), do: Map.take(ticket, @ticket_fields)

  defp check_steps(%Issue{} = issue, given) do
    cond do
      Issue.skips_step?(issue, :product) and Enum.any?(@ticket, &is_map_key(given, &1)) -> {:error, {:step_off, :product}}
      Issue.skips_step?(issue, :architect) and is_map_key(given, "plan") -> {:error, {:step_off, :architect}}
      Issue.skips_step?(issue, :demo) and given["record_demo"] == true -> {:error, {:step_off, :demo}}
      true -> :ok
    end
  end

  defp check_rules(%Ecto.Changeset{changes: %{plan: plan}} = changeset, %Task{project_id: project_id})
       when is_binary(plan) do
    with [_first | _rest] = cited <- ImplementationPlan.cited_rules(plan),
         ids = Enum.filter(cited, &ImplementationPlan.rule_id?/1),
         {:ok, found} = Learnings.list_learnings(project_id: project_id, ids: ids, status: :active),
         [_first | _rest] = unknown <- cited -- Enum.map(found, & &1.id) do
      add_error(
        changeset,
        :plan,
        "cites #{Enum.map_join(unknown, ", ", &"`#{&1}`")}, which is not a rule in force in this project; " <>
          "cite only ids your brief or `knowledge_search` gave you"
      )
    else
      _none_cited_or_all_found -> changeset
    end
  end

  defp check_rules(%Ecto.Changeset{} = changeset, %Task{}), do: changeset

  defp kept(%Round{ticket: nil}, %Issue{} = issue) do
    Map.reject(%{"priority" => issue.priority, "estimate" => issue.estimate}, fn {_field, value} -> is_nil(value) end)
  end

  defp kept(%Round{}, %Issue{}), do: %{}

  defp design(%Task{} = task, given) do
    options =
      case Pipeline.read_design(task) do
        %{options: options} -> options
        nil -> []
      end

    keys = Enum.map(options, & &1.key)

    case {given, Enum.find(options, &(&1.key == given["design"]))} do
      {_given, %{key: key, title: title}} ->
        {:ok, %{"design" => %{"key" => key, "title" => title}}}

      {%{"design" => _key}, nil} when keys == [] ->
        refuse("names an option, but no design options are saved; leave it out")

      {%{"design" => key}, nil} ->
        refuse("#{key} is not a saved design option; it is one of #{Enum.join(keys, ", ")}")

      {%{"plan" => _plan}, nil} ->
        {:ok, %{"design" => nil}}

      {_ticket_only, nil} ->
        {:ok, %{}}
    end
  end

  defp refuse(message), do: {:error, add_error(cast({%{}, %{design: :string}}, %{}, []), :design, message)}
end
