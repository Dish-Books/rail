defmodule Rail.Pipeline.Actions.AnswerQuestion do
  @moduledoc """
  Records the human's answer to one question the agent asked, replacing any earlier one.

  An answer can be changed, or given to a dismissed question, until `send_answers/1` sends the round. Saving the
  answer a question already holds changes nothing, so Rail's answer stays Rail's until a person says otherwise.
  """

  import Rail.Pipeline.Utils.TaskAttachments

  alias Rail.Pipeline.Schemas.Question
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Records `answer` against `question` as the scope's user.

  `images:` takes `%{name:, data:}` pictures to send with it, kept in the task's attachments folder, and
  `attachments:` the names of pictures the answer already holds that stay with it, which go first; with either,
  `answer` may be blank.
  """
  def answer_question(scope, question, answer, opts \\ [])

  def answer_question(%Scope{} = scope, %Question{delivered_at: nil, status: status} = question, answer, opts)
      when status in [:pending, :answered, :dismissed] and is_binary(answer) do
    images = Keyword.get(opts, :images, [])
    kept = Keyword.get(opts, :attachments, [])

    # An answer given as pictures alone is saved with no words, which read back as blank.
    held = if question.status == :answered, do: {question.answer || "", question.images}

    case {String.trim(answer), kept, images} do
      {"", [], []} -> {:error, :empty_answer}
      {trimmed, kept, []} when held == {trimmed, kept} -> {:ok, question}
      {trimmed, kept, images} -> record(scope, question, trimmed, kept, images)
    end
  end

  def answer_question(%Scope{}, %Question{}, _answer, _opts), do: {:error, :already_sent}

  defp record(%Scope{} = scope, %Question{} = question, answer, kept, images) do
    %Question{task: task} = question = Repo.preload(question, :task)

    with :ok <- validate_images(images),
         {:ok, kept} <- find_attachments(task, kept) do
      saved = kept ++ save_attachments(task, images)

      question
      |> Question.changeset(%{
        answer: answer,
        images: Enum.map(saved, & &1.file),
        status: :answered,
        answered_at: DateTime.utc_now(),
        answered_by_id: scope.user && scope.user.id
      })
      |> Repo.update()
    end
  end
end
