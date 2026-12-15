defmodule Rail.TracingDecorator do
  @moduledoc false

  use Decorator.Define, span: 0, span: 1

  def span(body, context), do: span([], body, context)

  def span(opts, body, context) do
    if context.name in Keyword.get(opts, :except, []) do
      body
    else
      name = String.replace_prefix("#{inspect(context.module)}.#{context.name}", "Rail.", "")

      quote do
        require OpenTelemetry.Tracer

        OpenTelemetry.Tracer.with_span unquote(name) do
          unquote(body)
        end
      end
    end
  end
end
