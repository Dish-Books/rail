defmodule Rail.Telemetry.FinchSpans do
  @moduledoc """
  A client span for each HTTP request Finch makes, backdated to its start since Finch reports it once it ends, and
  named by host so GitHub, Slack and the rest group apart.
  """

  alias OpenTelemetry.Span

  require OpenTelemetry.Tracer

  def attach do
    :telemetry.attach_many(
      __MODULE__,
      [[:finch, :request, :stop], [:finch, :request, :exception]],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  def handle_event(_event, %{duration: duration}, %{request: request} = metadata, _config) do
    end_time = :opentelemetry.timestamp()

    span =
      OpenTelemetry.Tracer.start_span("#{request.method} #{request.host}", %{
        kind: :client,
        start_time: end_time - duration,
        attributes: %{
          "http.request.method" => request.method,
          "server.address" => request.host,
          "url.path" => request.path
        }
      })

    record_result(span, metadata)
    Span.end_span(span)
  end

  defp record_result(span, %{result: {:ok, %Finch.Response{status: status}}}) do
    Span.set_attribute(span, "http.response.status_code", status)
    if status >= 400, do: Span.set_status(span, OpenTelemetry.status(:error))
  end

  defp record_result(span, %{result: {:error, error}}) do
    Span.set_status(span, OpenTelemetry.status(:error, Exception.message(error)))
  end

  defp record_result(span, %{kind: kind, reason: reason}) do
    Span.set_status(span, OpenTelemetry.status(:error, Exception.format_banner(kind, reason)))
  end

  defp record_result(_span, _streamed_result), do: :ok
end
