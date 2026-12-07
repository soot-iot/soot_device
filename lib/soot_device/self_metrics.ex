defmodule SootDevice.SelfMetrics do
  @moduledoc """
  A small set of BEAM measurements every device records about itself,
  chosen from Mobius's "What to measure" guide.

  `measure/0` is emitted as the telemetry event `[:soot_device, :vm]`
  by a `SootDevice.Sampler` (every 10 seconds by default):

  | measurement      | what it catches                                      |
  | ---------------- | ---------------------------------------------------- |
  | `:memory_kb`     | total memory allocated by the VM; leaks              |
  | `:process_count` | process leaks                                        |
  | `:run_queue`     | scheduler backlog, i.e. CPU saturation               |
  | `:atom_count`    | atom leaks, a guaranteed crash given enough uptime   |
  | `:port_count`    | port / file descriptor leaks                         |

  Each is registered with Mobius as a `summary` metric named
  `soot_device.vm.<measurement>`, the form MobiusSmarts reads. Values
  are integers so the summary arithmetic stays exact. MobiusSmarts
  watches the first three by default; the two counts normally sit
  perfectly still once the system is up, which leaves a change detector
  nothing to calibrate against, so they are recorded but not watched.
  """

  @event [:soot_device, :vm]
  @measurements [:memory_kb, :process_count, :run_queue, :atom_count, :port_count]
  @watched [:memory_kb, :process_count, :run_queue]

  @doc "The telemetry event the measurements are emitted as."
  @spec event() :: [atom()]
  def event, do: @event

  @doc "Take the measurements."
  @spec measure() :: %{required(atom()) => non_neg_integer()}
  def measure do
    %{
      memory_kb: div(:erlang.memory(:total), 1024),
      process_count: :erlang.system_info(:process_count),
      run_queue: :erlang.statistics(:total_run_queue_lengths),
      atom_count: :erlang.system_info(:atom_count),
      port_count: :erlang.system_info(:port_count)
    }
  end

  @doc "The `Telemetry.Metrics` definitions to register with Mobius."
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics, do: Enum.map(@measurements, &Telemetry.Metrics.summary(name(&1)))

  @doc "Names of the metrics MobiusSmarts watches by default."
  @spec watched() :: [String.t()]
  def watched, do: Enum.map(@watched, &name/1)

  defp name(measurement), do: Enum.join(@event ++ [measurement], ".")
end
