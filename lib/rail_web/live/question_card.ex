defmodule RailWeb.Live.QuestionCard do
  @moduledoc """
  The card for a run's unsent round, docked in the composer's place, and the answer being typed into it.

  What is typed and which question is open live here, so working in the card redraws the card and never the stage beside it.
  """
  use RailWeb, :live_component

  import RailWeb.Utils.ConsumeImages
  import RailWeb.Utils.RefuseImages

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:image_error, nil)
      |> assign(:held_images, [])
      |> allow_upload(:answer_images,
        accept: [".png", ".jpg", ".jpeg", ".gif", ".webp"],
        max_entries: 10,
        max_file_size: 10_000_000
      )

    {:ok, socket}
  end

  # The page redraws around the card while the agent works, so what is in the box is only
  # dropped once the question it was for has left the round.
  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:selected_id, fn -> nil end)
      |> assign_new(:answer_text, fn -> "" end)

    %{questions: questions, selected_id: selected_id} = socket.assigns

    # A card opened afresh starts where the person left off, as saving moves on to the next open question.
    if Enum.any?(questions, &(&1.id == selected_id)),
      do: {:ok, socket},
      else: {:ok, open(cancel_answer_images(socket), Enum.find(questions, hd(questions), &(&1.status == :pending)))}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :question, selected_question(assigns))

    ~H"""
    <div
      id={@id}
      data-qa="question-card"
      hidden={@hidden}
      class="shrink-0 px-4 pt-3 pb-4 border-t border-slate-200 dark:border-slate-700 space-y-2.5"
    >
      <.answer_field
        question={@question}
        questions={@questions}
        suggestions={@suggestions}
        answer_text={@answer_text}
        upload={@uploads.answer_images}
        held_images={@held_images}
        image_error={@image_error}
        task_id={@run.task_id}
        target={@myself}
      />
    </div>
    """
  end

  @impl true
  def handle_event("select_question", %{"question_id" => question_id}, socket) do
    case Enum.find(socket.assigns.questions, &(&1.id == question_id)) do
      %Question{} = question -> {:noreply, open(cancel_answer_images(socket), question)}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("select_option", %{"option" => option}, socket) do
    {:noreply, assign(socket, :answer_text, option)}
  end

  def handle_event("answer_form_change", params, socket) do
    socket = assign(socket, :answer_text, Map.get(params, "answer") || socket.assigns.answer_text)

    # A picture the box cannot take comes straight back out, with why, so what is left is what saves.
    socket =
      if params["_target"] == ["answer_images"] do
        {socket, error} = refuse_images(socket, :answer_images)
        assign(socket, :image_error, error)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("remove_answer_image", %{"ref" => ref}, socket) do
    socket = socket |> cancel_upload(:answer_images, ref) |> assign(:image_error, nil)
    {:noreply, socket}
  end

  def handle_event("remove_held_answer_image", %{"file" => file}, socket) do
    {:noreply, update(socket, :held_images, &List.delete(&1, file))}
  end

  def handle_event("answer_question", params, socket) do
    answer = params |> Map.get("answer", socket.assigns.answer_text) |> to_string() |> String.trim()
    {uploaded, _in_flight} = uploaded_entries(socket, :answer_images)

    if answer == "" and uploaded == [] and socket.assigns.held_images == [] do
      {:noreply, socket}
    else
      question_id = question_id(socket, params)
      images = consume_images(socket, :answer_images)
      {:noreply, saved(socket, question_id, answer_one(socket, question_id, answer, images))}
    end
  end

  def handle_event("dismiss_question", params, socket) do
    question_id = question_id(socket, params)

    dismissed =
      with {:ok, question} <- round_question(socket, question_id) do
        Pipeline.dismiss_question(question)
      end

    {:noreply, saved(cancel_answer_images(socket), question_id, dismissed)}
  end

  def handle_event("send_answers", _params, socket) do
    _sent = Pipeline.send_answers(socket.assigns.current_scope, socket.assigns.run)
    send(self(), :task_changed)
    {:noreply, socket}
  end

  def handle_event("dismiss_round", _params, socket) do
    _dismissed = Pipeline.dismiss_round(socket.assigns.run)
    send(self(), :task_changed)
    {:noreply, socket}
  end

  # The box opens on what the question already has: its saved answer, or while it is open the likely one.
  defp open(socket, %Question{} = question) do
    text =
      case question do
        %Question{status: :answered, answer: answer} -> answer || ""
        %Question{status: :pending, id: id} -> get_in(socket.assigns.suggestions, [id, :answer]) || ""
        %Question{} -> ""
      end

    held = if question.status == :answered, do: question.images || [], else: []

    socket
    |> assign(:selected_id, question.id)
    |> assign(:answer_text, text)
    |> assign(:held_images, held)
    |> assign(:image_error, nil)
  end

  # Pictures waiting in the box were for the question it was open on. Not after a save, whose pictures it consumed.
  defp cancel_answer_images(socket) do
    Enum.reduce(socket.assigns.uploads.answer_images.entries, socket, &cancel_upload(&2, :answer_images, &1.ref))
  end

  # A chip picked from a card drawn before the round moved may name a question that has left it.
  defp selected_question(%{questions: questions, selected_id: selected_id}) do
    Enum.find(questions, hd(questions), &(&1.id == selected_id))
  end

  defp question_id(socket, params), do: Map.get(params, "question_id") || socket.assigns.selected_id

  # Only a question of this card's round, so a crafted id cannot reach another task's.
  defp round_question(socket, question_id) do
    if Enum.any?(socket.assigns.questions, &(&1.id == question_id)),
      do: Pipeline.get_question(question_id),
      else: {:error, :not_found}
  end

  defp answer_one(socket, question_id, answer, images) do
    with {:ok, question} <- round_question(socket, question_id) do
      Pipeline.answer_question(socket.assigns.current_scope, question, answer,
        images: images,
        attachments: socket.assigns.held_images
      )
    end
  end

  # The saved question is folded in at once, so the card moves on to the next open
  # question without waiting for the page to read the round again.
  defp saved(socket, question_id, result) do
    questions =
      case result do
        {:ok, %Question{id: id} = question} ->
          Enum.map(socket.assigns.questions, &if(&1.id == id, do: question, else: &1))

        _not_saved ->
          socket.assigns.questions
      end

    send(self(), if(result == {:error, :already_sent}, do: :round_already_sent, else: :task_changed))

    socket = assign(socket, :questions, questions)

    next =
      Enum.find(questions, &(&1.status == :pending)) || selected_question(%{socket.assigns | selected_id: question_id})

    open(socket, next)
  end
end
