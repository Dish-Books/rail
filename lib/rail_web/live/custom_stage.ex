defmodule RailWeb.Live.CustomStage do
  @moduledoc """
  A custom stage's item: the markdown file its agent last saved, with when and which later stages get it, and the +
  beside each line that comments on it, as the Plan step's ticket and plan have, while the stage waits on approval.
  The comments are rows, and the conversation beside it sends them.
  """
  use RailWeb, :live_component

  import RailWeb.Utils.BuildDocumentBlocks
  import RailWeb.Utils.CalculateDocumentChanges
  import RailWeb.Utils.CalculateDocumentComments
  import RailWeb.Utils.ConsumeImages
  import RailWeb.Utils.RefuseImages
  import RailWeb.Utils.StageOutputRecipients

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:comment_image_error, nil)
      |> allow_upload(:comment_images,
        accept: [".png", ".jpg", ".jpeg", ".gif", ".webp"],
        max_entries: 10,
        max_file_size: 10_000_000
      )

    {:ok, socket}
  end

  @impl true
  def update(%{reload_comments: true}, socket), do: {:ok, assign_comments(socket)}

  def update(%{reload: true}, socket), do: {:ok, load(socket)}

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:draft, fn -> nil end)
      |> assign_new(:error, fn -> nil end)
      |> load()

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id={@id}
      data-qa="custom_stage"
      class="h-full min-w-0 overflow-y-auto px-6 @5xl:px-12 py-5 @5xl:py-6"
    >
      <p :if={@error} id={"#{@id}-error"} class="mb-3 text-xs text-red-600 dark:text-red-500">
        {@error}
      </p>

      <div
        :if={@output == nil and @as_of_versions == nil}
        id="custom-stage-no-output"
        data-qa="custom_stage_no_output"
        class="flex flex-col items-center text-center max-w-[16rem] mx-auto py-14"
      >
        <div class={[
          "flex items-center justify-center size-12 rounded-2xl ring-1",
          @finished &&
            "bg-amber-50 dark:bg-amber-950/40 text-amber-500 ring-amber-200 dark:ring-amber-900",
          !@finished &&
            "bg-slate-100 dark:bg-slate-800 text-slate-400 ring-slate-200 dark:ring-slate-700"
        ]}>
          <.icon name="pi-file-dashed" class="size-6" />
        </div>
        <p class="mt-3 text-sm font-semibold text-slate-900 dark:text-slate-100">
          {if @finished, do: "Finished without saving its file", else: "No file yet"}
        </p>
        <p class="mt-1 text-xs leading-relaxed text-slate-500 dark:text-slate-400">
          {if @finished,
            do:
              "The task waits here until #{@name} saves it. Message #{@name} to pick up where it left off.",
            else: "The markdown #{@name} saves shows here."}
        </p>
      </div>

      <.as_of_bar
        :if={@as_of_versions}
        what={@name}
        comment={@as_of}
        reader_id={@current_scope.user.id}
        view={@as_of_view}
        revision={@revision}
        working={@working}
        target={@as_of_target}
      />

      <.document_changes
        :if={@show_changes}
        changes={@as_of_changes}
        doc={:output}
        placed={@comments.placed}
        target={@myself}
      />

      <article
        :if={(@output || @as_of_versions) && !@show_changes}
        id="custom-stage-output"
        data-qa="custom_stage_output"
        class="max-w-3xl select-text"
      >
        <p
          :if={!@as_of_versions}
          id="custom-stage-saved"
          class="text-xs text-slate-500 dark:text-slate-400"
        >
          Saved {Calendar.strftime(@output.saved_at, "%b %-d, %H:%M")} UTC · {@recipients}
        </p>
        <div class={[!@as_of_versions && "mt-3"]}>
          <.changed_comments
            id="output-changed-comments"
            comments={@comments.lifted}
            target={@myself}
          />
          <.commentable_line
            :for={line <- @lines}
            line={line}
            layout={layout(line)}
            doc={:output}
            placed={@comments.placed}
            draft={
              @draft &&
                Map.merge(@draft, %{
                  upload: @uploads.comment_images,
                  image_error: @comment_image_error
                })
            }
            offered={@offered}
            target={@myself}
          />
        </div>
      </article>
    </div>
    """
  end

  @impl true
  def handle_event("open_document_comment", %{"doc" => "output", "key" => key}, socket) do
    socket =
      case socket.assigns.offered && Enum.find(socket.assigns.lines, &(&1.key == key)) do
        %{} = line ->
          socket
          |> cancel_comment_images()
          |> assign(:draft, %{
            doc: :output,
            key: line.key,
            kind: line.kind,
            label: line.label,
            text: line.text,
            occurrence: line.occurrence,
            body: nil
          })

        _gone_or_not_offered ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("change_plan_comment", params, socket) do
    socket =
      if params["_target"] == ["comment_images"] do
        {socket, error} = refuse_images(socket, :comment_images)
        assign(socket, :comment_image_error, error)
      else
        socket
      end

    socket =
      case {params["body"], socket.assigns.draft} do
        {body, %{} = draft} when is_binary(body) -> assign(socket, :draft, %{draft | body: body})
        _no_body_or_box -> socket
      end

    {:noreply, socket}
  end

  def handle_event("remove_comment_image", %{"ref" => ref}, socket) do
    socket = socket |> cancel_upload(:comment_images, ref) |> assign(:comment_image_error, nil)
    {:noreply, socket}
  end

  def handle_event("cancel_plan_comment", _params, socket) do
    socket = socket |> cancel_comment_images() |> assign(:draft, nil)
    {:noreply, socket}
  end

  def handle_event("save_plan_comment", %{"body" => body}, %{assigns: %{draft: %{} = draft}} = socket) do
    attrs = %{
      target: :output,
      body: body,
      element_kind: draft.kind,
      element_label: draft.label,
      element_occurrence: draft.occurrence,
      element_text: draft.text
    }

    case uploaded_entries(socket, :comment_images) do
      {_done, [_uploading | _rest]} -> {:noreply, socket}
      {_done, []} -> save_comment(socket, draft, body, attrs)
    end
  end

  def handle_event("save_plan_comment", _params, socket), do: {:noreply, socket}

  def handle_event("remove_plan_comment", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.all_comments, &(&1.id == id)) do
      %PlanComment{} = comment ->
        {:ok, _removed} = Pipeline.delete_plan_comment(socket.assigns.current_scope, comment)
        {:noreply, assign_comments(socket)}

      nil ->
        {:noreply, assign_comments(socket)}
    end
  end

  defp save_comment(socket, draft, body, attrs) do
    images = consume_images(socket, :comment_images)

    case Pipeline.create_plan_comment(socket.assigns.current_scope, socket.assigns.run, attrs, images) do
      {:ok, _comment} ->
        socket = socket |> assign(:draft, nil) |> assign(:error, nil) |> assign(:comment_image_error, nil)
        {:noreply, assign_comments(socket)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, assign(socket, :draft, %{draft | body: body})}

      {:error, reason} ->
        socket = socket |> assign(:draft, nil) |> assign(:error, message_for(reason)) |> load()
        {:noreply, socket}
    end
  end

  defp cancel_comment_images(socket) do
    socket = assign(socket, :comment_image_error, nil)
    Enum.reduce(socket.assigns.uploads.comment_images.entries, socket, &cancel_upload(&2, :comment_images, &1.ref))
  end

  defp load(socket) do
    %{task: task, run: run, name: name, as_of: as_of, as_of_view: view, current_scope: scope} = socket.assigns
    versions = as_of && Pipeline.read_comment_versions(scope, as_of)
    output = Enum.find(Pipeline.read_stage_outputs(task), &(&1.name == name))
    approved = run.stage_outcome == :done

    offered =
      versions == nil and output != nil and not approved and Task.works_stage?(task, run.role) and Run.can_chat?(run)

    socket
    |> assign(:output, output)
    |> assign_as_of(versions, view)
    |> assign(:lines, (versions && build_document_blocks(versions.shown.text)) || lines(output))
    |> assign(:finished, Run.state(run) == :stopped)
    |> assign(
      :recipients,
      stage_output_recipients(task.issue, name) <> if(approved, do: "", else: " once you approve it")
    )
    |> assign(:offered, offered)
    |> close_box_unless(offered)
    |> assign_comments()
  end

  defp assign_as_of(socket, %{shown: shown, after: later} = versions, view) do
    %{name: name, run: run} = socket.assigns
    changes = later && calculate_document_changes(build_document_blocks(shown.text), build_document_blocks(later.text))

    socket
    |> assign(:as_of_versions, versions)
    |> assign(:as_of_changes, changes)
    |> assign(:show_changes, view == "after" and changes != nil)
    |> assign(:working, if(changes == nil and Run.running?(run), do: name))
    |> assign(:revision, changes && %{agent: name, at: later.inserted_at, removed: changes.removed, added: changes.added})
  end

  defp assign_as_of(socket, nil, _view) do
    socket
    |> assign(:as_of_versions, nil)
    |> assign(:as_of_changes, nil)
    |> assign(:show_changes, false)
    |> assign(:working, nil)
    |> assign(:revision, nil)
  end

  defp lines(nil), do: []
  defp lines(output), do: build_document_blocks(output.markdown)

  defp assign_comments(%{assigns: %{as_of_versions: %{}, as_of: comment, lines: lines}} = socket),
    do: socket |> assign(:all_comments, []) |> assign(:comments, calculate_document_comments(lines, [{comment, 1}]))

  defp assign_comments(%{assigns: %{current_scope: scope, task: task}} = socket) do
    comments = Pipeline.list_plan_comments(scope, task)
    numbered = comments |> Enum.with_index(1) |> Enum.filter(&(elem(&1, 0).target == :output))

    socket
    |> assign(:all_comments, comments)
    |> assign(:comments, calculate_document_comments(socket.assigns.lines, numbered))
  end

  defp close_box_unless(socket, true), do: socket

  defp close_box_unless(%{assigns: %{draft: %{}}} = socket, false),
    do: socket |> cancel_comment_images() |> assign(:draft, nil)

  defp close_box_unless(socket, false), do: socket

  defp layout(%{kind: :code}), do: :code
  defp layout(%{kind: :table_row}), do: :table_row
  defp layout(_line), do: :text

  defp message_for(:no_output), do: "This stage's file was approved, so it takes no more comments."
  defp message_for(_chat_unavailable), do: "This stage cannot take a comment until it can be messaged."
end
