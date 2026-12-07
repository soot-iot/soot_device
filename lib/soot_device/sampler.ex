defmodule SootDevice.Sampler do
  @moduledoc """
  Calls a source function on an interval and emits what it returns as a
  telemetry event. This is what a stream's `sample interval: ...,
  source: ...` declaration runs, and how sampled values reach Mobius:
  the device's Mobius instance has a metric attached to the event for
  every `metric` the stream declares.

  The source returns a map. Its numeric values become the event's
  measurements; the metadata is `%{stream: name}`. When `:report_to` is
  set (immediate streams) the whole map is also reported as a row to
  that telemetry pipeline.

  A source that raises, exits or returns something other than a map is
  logged and skipped; the sampler keeps its schedule.

  ## Options

    * `:event` (required) — the telemetry event name.
    * `:source` (required) — zero-arity function.
    * `:interval` (required) — milliseconds between samples. The first
      sample is taken as soon as the sampler starts.
    * `:stream` — stream name for the event metadata and for reporting.
    * `:report_to` — `SootDeviceProtocol.Telemetry.Pipeline` server.
    * `:name` — process name.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Telemetry.Pipeline

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Emit `measurements` as `event`, keeping only the numeric values."
  @spec emit([atom()], map(), map()) :: :ok
  def emit(event, measurements, metadata \\ %{}) when is_map(measurements) do
    numeric = Map.filter(measurements, fn {_key, value} -> is_number(value) end)
    if numeric != %{}, do: :telemetry.execute(event, numeric, metadata)
    :ok
  end

  @impl true
  def init(opts) do
    state = %{
      event: Keyword.fetch!(opts, :event),
      source: Keyword.fetch!(opts, :source),
      interval: Keyword.fetch!(opts, :interval),
      stream: Keyword.get(opts, :stream),
      report_to: Keyword.get(opts, :report_to)
    }

    send(self(), :sample)
    {:ok, state}
  end

  @impl true
  def handle_info(:sample, state) do
    Process.send_after(self(), :sample, state.interval)
    sample(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp sample(state) do
    case state.source.() do
      %{} = measurements ->
        emit(state.event, measurements, %{stream: state.stream})
        report(state, measurements)

      other ->
        Logger.warning(
          "soot_device sampler #{inspect(state.event)}: source returned #{inspect(other)}, expected a map"
        )
    end
  catch
    kind, reason ->
      Logger.warning(
        "soot_device sampler #{inspect(state.event)}: source failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end

  defp report(%{report_to: nil}, _row), do: :ok
  defp report(_state, row) when row == %{}, do: :ok

  defp report(%{report_to: pipeline, stream: stream}, row) do
    case Pipeline.report(pipeline, stream, row) do
      {:ok, _seq} ->
        :ok

      {:error, reason} ->
        Logger.warning("soot_device sampler: row for #{stream} rejected: #{inspect(reason)}")
    end
  end
end
