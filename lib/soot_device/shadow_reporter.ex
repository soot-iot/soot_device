defmodule SootDevice.ShadowReporter do
  @moduledoc """
  Runs the `report` declarations of a device's `shadow` block: each
  value is pushed to the shadow's reported state once at start, and
  again every `:every` milliseconds when the declaration sets one.

  A value may be a literal or a zero-arity function, called each time.

  The shadow refuses a key that the backend's shadow declaration (in the
  contract bundle) does not list as a reported attribute. That is logged
  once per key, and the report keeps being tried, since a later bundle
  may declare it.

  ## Options

    * `:shadow` (required) — the `SootDeviceProtocol.Shadow.Sync` server.
    * `:reports` (required) — `[%{key: atom, value: term, every: ms | nil}]`.
    * `:name` — process name.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Shadow

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @impl true
  def init(opts) do
    reports = Keyword.fetch!(opts, :reports)
    Enum.each(reports, &send(self(), {:report, &1}))
    {:ok, %{shadow: Keyword.fetch!(opts, :shadow), refused: MapSet.new()}}
  end

  @impl true
  def handle_info({:report, report}, state) do
    if report.every, do: Process.send_after(self(), {:report, report}, report.every)
    {:noreply, note(state, report.key, push(state.shadow, report))}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp note(state, key, {:error, {:undeclared_attribute, _}}) do
    if not MapSet.member?(state.refused, key) do
      Logger.warning(
        "soot_device shadow report #{inspect(key)} refused: the backend's shadow does not " <>
          "declare it as a reported attribute"
      )
    end

    %{state | refused: MapSet.put(state.refused, key)}
  end

  defp note(state, key, _result), do: %{state | refused: MapSet.delete(state.refused, key)}

  defp push(shadow, %{key: key, value: value}) do
    value = if is_function(value, 0), do: value.(), else: value
    Shadow.Sync.report(shadow, key, value)
  catch
    kind, reason ->
      Logger.warning(
        "soot_device shadow report #{inspect(key)} failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end
end
