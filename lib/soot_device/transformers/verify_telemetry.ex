defmodule SootDevice.Transformers.VerifyTelemetry do
  @moduledoc """
  Compile-time checks on the `telemetry` block. A violation is a compile
  error (this is a transformer rather than a Spark verifier, whose
  failures are only warnings):

    * every stream says how it reports (`report :batch` or
      `report :immediate`), and stream names are unique;
    * a batch stream binds at least one metric, its resolution is a
      whole number of seconds, and it does not upload more often than
      its resolution;
    * `every:` / `resolution:` are not set on an immediate stream;
    * a field is bound or set at most once per stream;
    * `stat:` is only set on `:summary` metrics, `max_age:` only on
      `:last_value` metrics, and `max_age:` is a whole number of seconds
      not shorter than the stream's resolution.
  """

  use Spark.Dsl.Transformer

  alias SootDevice.{Duration, Info}
  alias Spark.Error.DslError

  @impl true
  def transform(dsl_state) do
    module = Spark.Dsl.Transformer.get_persisted(dsl_state, :module)
    streams = Info.streams(dsl_state)

    with :ok <- unique_names(streams, module),
         :ok <- verify_streams(streams, module) do
      {:ok, dsl_state}
    end
  end

  defp verify_streams(streams, module) do
    Enum.reduce_while(streams, :ok, fn stream, :ok ->
      case verify_stream(stream) do
        :ok -> {:cont, :ok}
        {:error, message} -> {:halt, error(module, stream, message)}
      end
    end)
  end

  defp unique_names(streams, module) do
    names = Enum.map(streams, & &1.name)

    case names -- Enum.uniq(names) do
      [] ->
        :ok

      [dup | _] ->
        {:error,
         DslError.exception(
           module: module,
           path: [:telemetry, :stream, dup],
           message: "stream #{inspect(dup)} is declared more than once"
         )}
    end
  end

  defp verify_stream(%{report: nil}),
    do: {:error, "needs `report :batch` or `report :immediate`"}

  defp verify_stream(stream) do
    with :ok <- verify_report(stream.report, stream),
         :ok <- verify_fields(stream),
         :ok <- verify_stats(stream) do
      verify_max_age(stream)
    end
  end

  defp verify_report(%{mode: :immediate} = report, _stream) do
    if report.every || report.resolution,
      do: {:error, "is immediate; `every:` and `resolution:` only apply to batch streams"},
      else: :ok
  end

  defp verify_report(%{mode: :batch} = report, stream) do
    resolution = Duration.to_ms(report.resolution || {1, :minute})
    every = Duration.to_ms(report.every || {5, :minute})

    cond do
      stream.metrics == [] ->
        {:error, "is a batch stream with no `metric`; there would be nothing to upload"}

      rem(resolution, 1_000) != 0 ->
        {:error, "has a resolution that is not a whole number of seconds"}

      every < resolution ->
        {:error, "uploads more often (`every:`) than its `resolution:`"}

      true ->
        :ok
    end
  end

  defp verify_fields(stream) do
    fields = Enum.map(stream.metrics ++ stream.constants, & &1.field)

    case fields -- Enum.uniq(fields) do
      [] -> :ok
      [dup | _] -> {:error, "sets field #{inspect(dup)} more than once"}
    end
  end

  defp verify_stats(stream) do
    case Enum.find(stream.metrics, &(&1.type != :summary and &1.stat != :average)) do
      nil ->
        :ok

      metric ->
        {:error, "sets `stat:` on #{inspect(metric.field)}, which is not a :summary metric"}
    end
  end

  defp verify_max_age(stream) do
    resolution = Duration.to_ms((stream.report && stream.report.resolution) || {1, :minute})

    Enum.find_value(stream.metrics, :ok, fn
      %{max_age: max_age} when max_age in [nil, :infinity] ->
        nil

      %{type: type, field: field} when type != :last_value ->
        {:error, "sets `max_age:` on #{inspect(field)}, which is not a :last_value metric"}

      %{max_age: max_age, field: field} ->
        ms = Duration.to_ms(max_age)

        cond do
          rem(ms, 1_000) != 0 ->
            {:error, "has a `max_age:` on #{inspect(field)} that is not whole seconds"}

          stream.report.mode == :batch and ms < resolution ->
            {:error, "has a `max_age:` on #{inspect(field)} shorter than its resolution"}

          true ->
            nil
        end
    end)
  end

  defp error(module, stream, message) do
    {:error,
     DslError.exception(
       module: module,
       path: [:telemetry, :stream, stream.name],
       message: "stream #{inspect(stream.name)} #{message}"
     )}
  end
end
