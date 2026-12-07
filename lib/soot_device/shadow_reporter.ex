defmodule SootDevice.ShadowReporter do
  @moduledoc """
  Runs the `report` declarations of a device's `shadow` block: each
  value is pushed to the shadow's reported state once at start, and
  again every `:every` milliseconds when the declaration sets one.

  A value may be a literal or a zero-arity function, called each time.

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
    {:ok, %{shadow: Keyword.fetch!(opts, :shadow)}}
  end

  @impl true
  def handle_info({:report, report}, state) do
    if report.every, do: Process.send_after(self(), {:report, report}, report.every)
    push(state.shadow, report)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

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
