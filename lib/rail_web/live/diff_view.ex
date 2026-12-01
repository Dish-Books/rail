defmodule RailWeb.Live.DiffView do
  @moduledoc """
  The diff pane and everything it holds, the task page's Diff item: the whole branch, the uncommitted work or
  one commit against its first parent, picked in the toolbar, with the reader's comments, which the Review
  tray sends. A merge's view takes no comments.

  The diff is read off the task's checkout on mount, when the page asks with `reload`, and when HEAD or the
  checkout's status has moved since; a file whose digest has not moved keeps its highlighting. Marking a
  file read is per person and pinned to the file as it was read. The pane is drawn again only when the files
  in it, the filter or the stray comments change; otherwise each part an event moved, the toolbar, the file
  list or a file, is sent its own update, so the browser patches that part and not the whole diff.

  A merge puts the diff away: the header's Merge says so with `merging` before it starts, and a task merging
  or merged keeps it away. The browser walks every row of a large diff each time the page around it changes,
  which a merge does several times; a refused merge brings it back.
  """
  use RailWeb, :live_component

  import RailWeb.Utils.CalculateDiffPane
  import RailWeb.Utils.ConsumeImages
  import RailWeb.Utils.RefuseImages
  import RailWeb.Utils.TestFile

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Task
  alias RailWeb.Live.DiffFile
  alias RailWeb.Live.DiffFileTree
  alias RailWeb.Live.DiffToolbar

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:comment_image_error, nil)
      |> allow_upload(:comment_images,
        accept: [".png", ".jpg", ".jpeg", ".gif", ".webp"],
        max_entries: 10,
        max_file_size: 10_000_000,
        progress: &comment_image_progress/3
      )

    {:ok, socket}
  end

  @impl true
  def update(%{reload_comments: true}, socket) do
    socket = if put_away?(socket.assigns), do: socket, else: socket |> assign_comments() |> sync_pane()

    {:ok, socket}
  end

  def update(%{reload: true}, socket) do
    socket = if socket.assigns.loading? or put_away?(socket.assigns), do: socket, else: load_diff(socket)

    {:ok, socket}
  end

  def update(%{merging: merging}, socket) do
    socket = socket |> assign(:merging, merging) |> refresh()

    {:ok, socket}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:opened, fn -> nil end)
      |> assign_new(:view, fn -> :branch end)
      |> assign_new(:wrap, fn -> :scroll end)
      |> assign_new(:query, fn -> "" end)
      |> assign_new(:hide_tests, fn -> false end)
      |> assign_new(:show_files, fn -> true end)
      |> assign_new(:collapsed, fn -> [] end)
      |> assign_new(:auto_collapsed, fn -> MapSet.new() end)
      |> assign_new(:selected_file, fn -> nil end)
      |> assign_new(:expanded_gaps, fn -> %{} end)
      |> assign_new(:loaded, fn -> [] end)
      |> assign_new(:highlighted, fn -> %{} end)
      |> assign_new(:files, fn -> [] end)
      |> assign_new(:history, fn -> nil end)
      |> assign_new(:dirty?, fn -> false end)
      |> assign_new(:fingerprint, fn -> :unread end)
      |> assign_new(:comments, fn -> [] end)
      |> assign_new(:open_comments, fn -> [] end)
      |> assign_new(:comment_list, fn -> :files end)
      |> assign_new(:selected_comment, fn -> nil end)
      |> assign_new(:draft, fn -> nil end)
      |> assign_new(:loading?, fn -> true end)
      |> assign_new(:merging, fn -> false end)

    socket = if socket.assigns.focus_file, do: assign(socket, :selected_file, socket.assigns.focus_file), else: socket
    {socket, picked?} = open(socket)

    {:ok, refresh(socket, picked?)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="diff-view" data-qa="diff_view" class="h-full flex flex-col min-h-0">
      <div
        :if={@put_away}
        id="diff-put-away"
        data-qa="diff_put_away"
        class="flex-1 flex flex-col items-center justify-center text-center p-8"
      >
        <.icon name="pi-git-merge" class="w-12 h-12 text-slate-400 dark:text-slate-500 mb-3" />
        <p class="text-sm font-medium text-slate-900 dark:text-slate-100">
          {if Task.finalize_state(@task) == :merged,
            do: "Merged into #{@task.project.default_branch}.",
            else: "Merging into #{@task.project.default_branch}."}
        </p>
        <p class="mt-1 text-sm text-slate-500 dark:text-slate-400">
          {if Task.finalize_state(@task) == :merged,
            do: "The pull request keeps the diff.",
            else: "The diff comes back if GitHub refuses the merge."}
        </p>
        <.link
          :if={@task.pr_url}
          href={@task.pr_url}
          target="_blank"
          rel="noopener"
          class="mt-3 text-sm font-medium text-blue-600 dark:text-blue-400 hover:underline"
        >
          Open the pull request
        </.link>
      </div>

      <div
        :if={@loading? and not @put_away}
        id="diff-loading"
        data-qa="diff_loading"
        aria-busy="true"
        class="h-full space-y-3 p-6"
      >
        <div class="h-4 w-1/3 rounded bg-slate-200 dark:bg-slate-800 motion-safe:animate-pulse" />
        <div
          :for={width <- ["w-full", "w-11/12", "w-4/5"]}
          class={["h-2.5 rounded bg-slate-100 dark:bg-slate-800/60 motion-safe:animate-pulse", width]}
        />
      </div>

      <div :if={not @loading? and not @put_away} class="flex-1 min-h-0">
        <.diff_pane
          frame={@frame}
          toolbar={@toolbar}
          tree={@tree}
          sections={@sections}
          reader_id={@current_scope.user.id}
          target={@myself}
        />
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("pick_commit", %{"commit" => picked}, socket) do
    view =
      case picked do
        "branch" -> :branch
        "uncommitted" -> :uncommitted
        sha -> if Enum.any?(socket.assigns.history.commits, &(&1.sha == sha)), do: {:commit, sha}
      end

    socket = if view, do: socket |> new_view(view) |> load_diff(), else: socket

    {:noreply, socket}
  end

  def handle_event("select_diff_wrap", %{"wrap" => wrap}, socket) do
    socket = socket |> assign(:wrap, if(wrap == "wrap", do: :wrap, else: :scroll)) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("filter_diff_files", %{"query" => query}, socket) do
    socket = socket |> assign(:query, query) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("toggle_test_files", _params, socket) do
    socket = socket |> assign(:hide_tests, not socket.assigns.hide_tests) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("toggle_file_list", _params, socket) do
    socket = socket |> assign(:show_files, not socket.assigns.show_files) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("toggle_collapsed", %{"path" => path}, socket) do
    collapsed = toggle(socket.assigns.collapsed, path, path not in socket.assigns.collapsed)

    socket = socket |> assign(:collapsed, collapsed) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("load_large_diff", %{"path" => path}, socket) do
    socket = socket |> assign(:loaded, toggle(socket.assigns.loaded, path, true)) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("select_diff_file", %{"path" => path}, socket) do
    socket =
      socket
      |> assign(:selected_file, path)
      |> assign(:collapsed, toggle(socket.assigns.collapsed, path, false))
      |> push_event("diff:scroll_to", %{path: path})
      |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("toggle_viewed", %{"path" => path, "digest" => digest}, socket) do
    read_already? = Enum.any?(socket.assigns.files, &(&1.path == path and &1.viewed?))

    {:ok, _marked} =
      Git.set_file_viewed(socket.assigns.current_scope, socket.assigns.task, :diff, path, digest, not read_already?)

    files =
      Enum.map(socket.assigns.files, fn file ->
        if file.path == path, do: %{file | viewed?: not read_already? and file.digest == digest}, else: file
      end)

    socket =
      socket
      |> assign(:collapsed, toggle(socket.assigns.collapsed, path, not read_already?))
      |> fold_away_read_files(files)
      |> assign(:files, files)

    socket = if read_already?, do: socket, else: go_to_next_unread(socket, path)

    {:noreply, sync_pane(socket)}
  end

  def handle_event("expand_gap", params, socket) do
    %{"path" => path, "gap_index" => index, "start_line" => start_line, "end_line" => end_line} = params

    case Enum.find(socket.assigns.files, &(&1.path == path)) do
      %{} ->
        {key, lines} =
          Git.expand_diff_gap(
            socket.assigns.task,
            path,
            String.to_integer(index),
            String.to_integer(start_line),
            String.to_integer(end_line),
            revision(socket.assigns.view)
          )

        socket = socket |> assign(:expanded_gaps, Map.put(socket.assigns.expanded_gaps, key, lines)) |> sync_pane()

        {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("open_diff_comment", %{"path" => path, "kind" => kind} = params, socket) do
    number = if kind == "deleted", do: params["old_line"], else: params["new_line"]
    rows = socket.assigns.files |> Enum.filter(&(&1.path == path)) |> Enum.flat_map(& &1.rows)

    row =
      with true <- commentable?(socket.assigns),
           {line, ""} <- Integer.parse(number || "") do
        Enum.find(rows, &(&1.kind == :line and to_string(&1.line_kind) == kind and line_number(&1) == line))
      end

    socket =
      case row do
        %{line_kind: line_kind, text: text} ->
          draft =
            Map.merge(written_in(socket.assigns.view), %{
              path: path,
              line_kind: line_kind,
              line: line_number(row),
              line_text: text,
              context_text: DiffComment.calculate_context_text(rows, row)
            })

          socket |> cancel_comment_images() |> assign(:draft, draft) |> sync_pane()

        _no_such_line ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("cancel_diff_comment", _params, socket) do
    socket = socket |> cancel_comment_images() |> assign(:draft, nil) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("change_diff_comment", _params, %{assigns: %{draft: nil}} = socket), do: {:noreply, socket}

  def handle_event("change_diff_comment", %{"body" => body} = params, socket) do
    socket = assign(socket, :draft, Map.put(socket.assigns.draft, :body, body))

    socket =
      if params["_target"] == ["comment_images"] do
        {socket, error} = refuse_images(socket, :comment_images)
        assign(socket, :comment_image_error, error)
      else
        socket
      end

    socket = sync_pane(socket)
    {:noreply, socket}
  end

  def handle_event("remove_comment_image", %{"ref" => ref}, socket) do
    socket = socket |> cancel_upload(:comment_images, ref) |> assign(:comment_image_error, nil) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("save_diff_comment", _params, %{assigns: %{draft: nil}} = socket), do: {:noreply, socket}

  def handle_event("save_diff_comment", %{"body" => body}, socket) do
    %{current_scope: scope, task: task, draft: draft} = socket.assigns
    images = consume_images(socket, :comment_images)

    case Pipeline.create_diff_comment(scope, task, Map.put(draft, :body, body), images) do
      {:ok, _comment} ->
        socket =
          socket |> assign_comments() |> assign(:draft, nil) |> assign(:comment_image_error, nil) |> sync_pane()

        {:noreply, socket}

      {:error, _changeset_or_reason} ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_diff_comment", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.comments, &(&1.id == id and &1.status == :unsent)) do
      %{} = comment ->
        {:ok, _removed} = Pipeline.delete_diff_comment(socket.assigns.current_scope, comment)
        socket = socket |> assign_comments() |> sync_pane()

        {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("resolve_diff_comment", %{"id" => id, "resolved" => resolved}, socket) do
    %{comments: comments, current_scope: %{user: %{id: user_id}}} = socket.assigns

    case Enum.find(comments, &(&1.id == id and &1.user_id == user_id)) do
      %{} = comment ->
        {_outcome, _comment_or_reason} =
          Pipeline.set_diff_comment_resolved(socket.assigns.current_scope, comment, resolved == "true")

        socket =
          socket
          |> assign(:open_comments, List.delete(socket.assigns.open_comments, id))
          |> assign_comments()
          |> sync_pane()

        {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_diff_comment", %{"id" => id}, socket) do
    socket =
      socket
      |> assign(:open_comments, toggle(socket.assigns.open_comments, id, id not in socket.assigns.open_comments))
      |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("select_diff_list", %{"list" => list}, socket) do
    socket = socket |> assign(:comment_list, if(list == "comments", do: :comments, else: :files)) |> sync_pane()

    {:noreply, socket}
  end

  def handle_event("select_diff_comment", %{"id" => id}, socket), do: {:noreply, select_comment(socket, id)}

  defp refresh(socket, picked? \\ false) do
    put_away = put_away?(socket.assigns)
    socket = assign(socket, :put_away, put_away)

    cond do
      not connected?(socket) or put_away ->
        socket

      picked? and is_binary(socket.assigns.open[:comment]) ->
        socket |> load_diff(true) |> select_comment(socket.assigns.open.comment)

      picked? or socket.assigns.fingerprint != fingerprint(socket.assigns.task) ->
        load_diff(socket, picked?)

      true ->
        sync_pane(socket)
    end
  end

  defp put_away?(%{merging: merging, task: task}), do: merging or Task.finalize_state(task) in [:merging, :merged]

  defp open(%{assigns: %{open: %{at: at} = open, opened: opened}} = socket) when at != opened do
    view = open[:view] || if(is_binary(open[:commit]), do: {:commit, open.commit}, else: :branch)
    focus_file = socket.assigns.focus_file
    hide_tests = socket.assigns.hide_tests and not (is_binary(focus_file) and test_file?(focus_file))

    {socket |> new_view(view) |> assign(:opened, at) |> assign(:hide_tests, hide_tests), true}
  end

  defp open(socket), do: {socket, false}

  defp new_view(socket, view) do
    socket
    |> assign(:view, view)
    |> assign(:expanded_gaps, %{})
    |> assign(:loaded, [])
    |> assign(:collapsed, [])
    |> assign(:auto_collapsed, MapSet.new())
    |> assign(:selected_file, socket.assigns.focus_file)
    |> cancel_comment_images()
    |> assign(:draft, nil)
  end

  defp cancel_comment_images(socket) do
    socket =
      Enum.reduce(socket.assigns.uploads.comment_images.entries, socket, &cancel_upload(&2, :comment_images, &1.ref))

    assign(socket, :comment_image_error, nil)
  end

  defp comment_image_progress(:comment_images, _entry, socket), do: {:noreply, sync_pane(socket)}

  defp load_diff(socket, followed? \\ false) do
    %{current_scope: scope, task: task, highlighted: highlighted} = socket.assigns
    history = Git.load_branch_history(task, for(%{head: head} <- Pipeline.read_review(task), is_binary(head), do: head))

    view =
      with {:commit, sha} <- socket.assigns.view,
           false <- Enum.any?(history.commits, &(&1.sha == sha)) do
        :branch
      else
        _known -> socket.assigns.view
      end

    previous = Enum.concat(Map.values(highlighted))
    files = diff(scope, task, view, previous)

    {view, files} =
      if followed? and lacks_file?(view, files, socket.assigns.focus_file),
        do: {:branch, diff(scope, task, :branch, previous)},
        else: {view, files}

    present? = Task.checkout_present?(task)

    socket
    |> assign(:view, view)
    |> assign(:history, history)
    |> assign(:dirty?, present? and Git.checkout_dirty?(task))
    |> assign(:fingerprint, fingerprint(task))
    |> fold_away_read_files(files)
    |> assign(:files, files)
    |> assign(:highlighted, highlighted |> Map.take([:branch]) |> Map.put(view, files))
    |> assign_comments()
    |> assign(:loading?, false)
    |> sync_pane()
  end

  defp lacks_file?(view, files, file) when view != :branch and is_binary(file),
    do: not Enum.any?(files, &(&1.path == file))

  defp lacks_file?(_view, _files, _file), do: false

  defp select_comment(socket, id) do
    %{comments: comments, query: query, hide_tests: hide_tests} = socket.assigns

    case Enum.find(comments, &(&1.id == id)) do
      %{path: path} = comment ->
        hidden? = not String.contains?(String.downcase(path), String.downcase(query))

        socket
        |> assign(:selected_comment, id)
        |> assign(:collapsed, toggle(socket.assigns.collapsed, path, false))
        |> assign(:open_comments, toggle(socket.assigns.open_comments, id, comment.status == :resolved))
        |> assign(:query, if(hidden?, do: "", else: query))
        |> assign(:hide_tests, hide_tests and not test_file?(path))
        |> push_event("diff:scroll_to", %{id: "diff-comment-#{id}"})
        |> sync_pane()

      nil ->
        socket
    end
  end

  defp sync_pane(socket) do
    pane = socket.assigns |> pane_state() |> calculate_diff_pane()
    parts = parts(pane)
    told = socket.private[:told] || %{}

    socket =
      if redraw?(socket, pane.frame) do
        drawn = parts(socket.assigns)
        for {key, part} <- told, Map.get(drawn, key) != part, do: tell(key, parts[key])

        socket
        |> assign(:frame, pane.frame)
        |> assign(:toolbar, pane.toolbar)
        |> assign(:tree, pane.tree)
        |> assign(:sections, pane.sections)
      else
        for {key, part} <- Enum.sort_by(parts, &holds_box?(elem(&1, 1))), Map.get(told, key) != part, do: tell(key, part)

        socket
      end

    put_private(socket, :told, parts)
  end

  defp redraw?(socket, frame) do
    socket.assigns[:frame] != frame or changed?(socket, :loading?) or changed?(socket, :put_away)
  end

  defp parts(%{toolbar: toolbar, tree: tree, sections: sections}) do
    Map.new(
      [{{DiffToolbar, "diff-toolbar"}, toolbar}, {{DiffFileTree, "diff-file-tree"}, tree}] ++
        for({id, section} <- sections, do: {{DiffFile, id}, section})
    )
  end

  defp parts(_never_drawn), do: %{}

  defp holds_box?(%{segments: segments}), do: Enum.any?(segments, & &1.draft)
  defp holds_box?(_part), do: false

  defp tell(_key, nil), do: :ok
  defp tell({module, id}, assigns), do: send_update(module, Map.put(assigns, :id, id))

  defp pane_state(assigns) do
    %{
      files: assigns.files,
      filter: assigns.view,
      task_id: assigns.task.id,
      picker: %{
        view: assigns.view,
        history: assigns.history,
        dirty?: assigns.dirty?,
        parent: picked(assigns)
      },
      wrap: assigns.wrap,
      query: assigns.query,
      hide_tests: assigns.hide_tests,
      show_file_tree: assigns.show_files,
      collapsed: assigns.collapsed,
      expanded_gaps: assigns.expanded_gaps,
      loaded: [assigns.focus_file | assigns.loaded],
      selected_file: assigns.selected_file,
      scroll_to: assigns.focus_file,
      target: assigns.myself,
      empty_message: empty_message(assigns.view),
      comments: assigns.comments,
      reader_id: assigns.current_scope.user.id,
      open_comments: assigns.open_comments,
      comment_list: assigns.comment_list,
      selected_comment: assigns.selected_comment,
      draft: assigns.draft && Map.merge(assigns.draft, comment_upload(assigns)),
      commentable?: commentable?(assigns)
    }
  end

  defp comment_upload(%{uploads: %{comment_images: upload}, comment_image_error: error}),
    do: %{upload: %{upload | entries: Enum.reject(upload.entries, & &1.cancelled?)}, image_error: error}

  defp assign_comments(socket) do
    %{current_scope: scope, task: task, open_comments: open} = socket.assigns
    comments = Pipeline.list_diff_comments(scope, task)
    resolved = for %{status: :resolved, id: id} <- comments, do: id

    socket |> assign(:comments, comments) |> assign(:open_comments, Enum.filter(open, &(&1 in resolved)))
  end

  defp picked(%{view: {:commit, sha}, history: %{commits: commits}}), do: Enum.find(commits, &(&1.sha == sha))
  defp picked(_assigns), do: nil

  defp commentable?(assigns), do: not match?(%{merge?: true}, picked(assigns))

  defp revision({:commit, sha}), do: sha
  defp revision(_worktree), do: :worktree

  defp written_in({:commit, sha}), do: %{filter: :commit, commit: sha}
  defp written_in(filter), do: %{filter: filter}

  defp fingerprint(%Task{} = task) do
    if Task.checkout_present?(task), do: Git.branch_fingerprint(task)
  end

  defp fold_away_read_files(socket, files) do
    {read, unread} = Enum.split_with(files, & &1.viewed?)

    fresh =
      Enum.reject(read, fn file ->
        MapSet.member?(socket.assigns.auto_collapsed, file.path) or file.path == socket.assigns.focus_file
      end)

    socket
    |> assign(:collapsed, Enum.uniq(Enum.map(fresh, & &1.path) ++ socket.assigns.collapsed))
    |> assign(:auto_collapsed, forget(socket.assigns.auto_collapsed, read, unread))
  end

  defp forget(auto_collapsed, read, unread) do
    auto_collapsed
    |> MapSet.union(MapSet.new(read, & &1.path))
    |> MapSet.difference(MapSet.new(unread, & &1.path))
  end

  defp diff(scope, task, view, previous_files) do
    case Git.load_diff(scope, task, view, previous_files) do
      {:ok, files} -> files
      {:error, :no_checkout} -> []
    end
  end

  defp go_to_next_unread(socket, path) do
    {before, after_read} = Enum.split_while(socket.assigns.files, &(&1.path != path))
    hide_tests = socket.assigns.hide_tests

    case Enum.find(after_read ++ before, &(not &1.viewed? and not (hide_tests and test_file?(&1.path)))) do
      %{path: next} ->
        socket
        |> assign(:selected_file, next)
        |> assign(:collapsed, toggle(socket.assigns.collapsed, next, false))
        |> push_event("diff:scroll_to", %{path: next})

      nil ->
        socket
    end
  end

  defp line_number(%{line_kind: :deleted, old_line: line}), do: line
  defp line_number(%{new_line: line}), do: line

  defp toggle(paths, path, true), do: Enum.uniq([path | paths])
  defp toggle(paths, path, false), do: List.delete(paths, path)

  defp empty_message(:uncommitted), do: "Everything in the checkout is committed."
  defp empty_message(:branch), do: "Nothing has been changed on this branch yet."
  defp empty_message({:commit, _sha}), do: "This commit changed nothing that can be shown."
end
