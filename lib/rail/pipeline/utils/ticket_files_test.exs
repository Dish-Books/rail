defmodule Rail.Pipeline.Utils.TicketFilesTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.TicketFiles

  alias Rail.Issues
  alias Rail.Issues.Schemas.Comment
  alias Rail.Pipeline

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Ticket Files"})

    {:ok, task} = Pipeline.create_task(issue, :plan)

    asset = fn holder, file ->
      name = "#{Ecto.UUID.generate()}-#{file}"

      %{
        name: name,
        key: "#{holder.id}/#{name}",
        url: "https://rail.example.com/issues/#{holder.id}/assets/#{name}",
        path: Path.join([task.scratch_path, "ticket-files", name])
      }
    end

    put_description = &(issue |> Ecto.Changeset.change(description: &1) |> Repo.update!())

    %{issue: issue, task: task, bucket: stub_bucket(), asset: asset, put_description: put_description}
  end

  test "each file the ticket and its comments link is written at its ticket-files path, one the bucket lost left out",
       %{issue: issue, task: task, bucket: bucket, asset: asset, put_description: put_description} do
    [rules, home, lost] = for name <- ["mobile-rules.pdf", "Home-V2.pdf", "gone.png"], do: asset.(issue, name)
    put_bucket_object(bucket, rules.key, "application/pdf", "RULES")
    put_bucket_object(bucket, home.key, "application/pdf", "HOME")

    put_description.("Rules: [mobile rules.pdf](#{rules.url})\n\n![shot](#{lost.url})")
    Repo.insert!(%Comment{issue_id: issue.id, body: "The home design: [Home](#{home.url}). Same rules: #{rules.url}"})

    assert Enum.sort(Pipeline.read_turn_files(ticket_files(task))) ==
             Enum.sort([
               %{path: rules.path, data: "RULES", mode: 0o644},
               %{path: home.path, data: "HOME", mode: 0o644}
             ])

    assert Enum.any?(Pipeline.list_turn_files(task), &(&1.path == rules.path))

    brief = format_ticket_files(task)

    for %{url: url, path: path} <- [rules, home, lost], do: assert(brief =~ "- #{url} is at #{path}\n")
  end

  test "a file over 10 MB is listed but not written", %{task: task, issue: issue, bucket: bucket} = context do
    big = context.asset.(issue, "big.mov")
    put_bucket_object(bucket, big.key, "video/quicktime", :binary.copy("x", 10 * 1_048_576 + 1))
    context.put_description.("[demo](#{big.url})")

    assert [%{path: path, object: key, max_bytes: 10_485_760}] = ticket_files(task)
    assert {path, key} == {big.path, big.key}
    assert Pipeline.read_turn_files(ticket_files(task)) == []
    assert format_ticket_files(task) =~ "- #{big.url} is at #{big.path}"
  end

  test "a ticket linking no file of its project's tickets has nothing written or listed",
       %{task: task, github_project: github_project, bucket: bucket} = context do
    assert ticket_files(task) == []
    assert format_ticket_files(task) == ""

    {:ok, elsewhere} = Issues.create_issue(system_scope(), github_project, %{origin: :form, title: "Elsewhere"})
    other = context.asset.(elsewhere, "secret.pdf")
    put_bucket_object(bucket, other.key, "application/pdf", "SECRET")
    context.put_description.("See [secret](#{other.url}) and https://example.com/spec.pdf")

    assert ticket_files(task) == []
    assert format_ticket_files(task) == ""
  end

  test "a file another ticket of the project holds is written too",
       %{project: project, task: task, bucket: bucket} = context do
    {:ok, parent} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Parent"})
    %{path: path} = spec = context.asset.(parent, "spec.pdf")
    put_bucket_object(bucket, spec.key, "application/pdf", "SPEC")
    context.put_description.("From the parent: [spec](#{spec.url})")

    assert [%{path: ^path, data: "SPEC"}] = Pipeline.read_turn_files(ticket_files(task))
  end
end
