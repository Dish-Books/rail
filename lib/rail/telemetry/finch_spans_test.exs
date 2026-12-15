defmodule Rail.Telemetry.FinchSpansTest do
  use ExUnit.Case, async: false

  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  setup do
    :otel_tracer_provider.force_flush()
    :otel_batch_processor.set_exporter(:otel_exporter_pid, self())

    %{request: Finch.Request.build("POST", "https://api.github.com/repos/rail/rail/pulls", [], "", [])}
  end

  test "a request becomes a client span named for its method and host", %{request: request} do
    :telemetry.execute([:finch, :request, :stop], %{duration: 1_000}, %{
      request: request,
      result: {:ok, %Finch.Response{status: 200}}
    })

    :otel_tracer_provider.force_flush()

    assert_receive {:span,
                    span(
                      name: "POST api.github.com",
                      kind: :client,
                      status: :undefined,
                      attributes: attributes
                    )}

    assert %{
             "http.request.method" => "POST",
             "server.address" => "api.github.com",
             "url.path" => "/repos/rail/rail/pulls",
             "http.response.status_code" => 200
           } = :otel_attributes.map(attributes)
  end

  test "an error status marks the span as an error", %{request: request} do
    :telemetry.execute([:finch, :request, :stop], %{duration: 1_000}, %{
      request: request,
      result: {:ok, %Finch.Response{status: 503}}
    })

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "POST api.github.com", status: {:status, :error, ""})}
  end

  test "a failed request marks the span as an error with the reason", %{request: request} do
    :telemetry.execute([:finch, :request, :stop], %{duration: 1_000}, %{
      request: request,
      result: {:error, %Mint.TransportError{reason: :timeout}}
    })

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "POST api.github.com", status: {:status, :error, "timeout"})}
  end

  test "a streamed request becomes a span without a status code", %{request: request} do
    :telemetry.execute([:finch, :request, :stop], %{duration: 1_000}, %{request: request, result: {:ok, []}})

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "POST api.github.com", status: :undefined, attributes: attributes)}

    assert :otel_attributes.map(attributes) == %{
             "http.request.method" => "POST",
             "server.address" => "api.github.com",
             "url.path" => "/repos/rail/rail/pulls"
           }
  end

  test "a request that raises marks the span as an error", %{request: request} do
    :telemetry.execute([:finch, :request, :exception], %{duration: 1_000}, %{
      request: request,
      kind: :exit,
      reason: :killed,
      stacktrace: []
    })

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "POST api.github.com", status: {:status, :error, "** (exit) killed"})}
  end
end
