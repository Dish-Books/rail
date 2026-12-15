defmodule Rail.TracingDecoratorTest do
  use ExUnit.Case, async: false

  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  defmodule TestContext do
    @moduledoc false
    use Rail.TracingDecorator

    alias Rail.TracingDecoratorTest.TestActions

    @decorate_all span(except: [:plain_text])

    defdelegate list_issues(project_id, opts \\ []), to: TestActions

    def plain_text(_text), do: OpenTelemetry.Tracer.current_span_ctx()
  end

  defmodule TestActions do
    @moduledoc false
    def list_issues(project_id, opts), do: {:ok, project_id, opts}
  end

  defmodule TestHelpers do
    @moduledoc false
    use Rail.TracingDecorator

    @decorate span()
    def render_diff(diff), do: {:ok, diff}
  end

  setup do
    :otel_tracer_provider.force_flush()
    :otel_batch_processor.set_exporter(:otel_exporter_pid, self())
  end

  test "a context's delegate runs inside a span named for the context and function" do
    assert {:ok, 7, []} = TestContext.list_issues(7)

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "TracingDecoratorTest.TestContext.list_issues")}
  end

  test "a function decorated on its own runs inside a span named for it" do
    assert {:ok, "diff"} = TestHelpers.render_diff("diff")

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "TracingDecoratorTest.TestHelpers.render_diff")}
  end

  test "an excepted function runs outside any span" do
    assert :undefined = TestContext.plain_text("text")
  end
end
