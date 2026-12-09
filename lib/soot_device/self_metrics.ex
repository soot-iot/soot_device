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
  are integers so the summary arithmetic stays exact.

  MobiusSmarts watches the first three by default, each with a
  tolerance, the size of change worth reporting (`tolerances/0`, see
  `SootDevice.Health.Source`): 10 % for memory, which moves by several
  percent whenever a large process is collected; 5 % for the process
  count, which on an idle device does not move at all; a quarter of a
  runnable process for the run queue, which is zero on an idle device
  and shows one in a single sample now and then. The two counts are
  recorded but not watched; to watch one, declare it with a tolerance
  (`watch "soot_device.vm.atom_count", tolerance: {:relative, 0.1}`).
  """

  @event [:soot_device, :vm]
  @measurements [:memory_kb, :process_count, :run_queue, :atom_count, :port_count]
  @watched [:memory_kb, :process_count, :run_queue]
  @tolerances [
    memory_kb: {:relative, 0.1},
    process_count: {:relative, 0.05},
    run_queue: {:absolute, 0.25}
  ]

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

  @doc """
  The size of change worth reporting for each watched metric (see
  `SootDevice.Health.Source`), by metric name.
  """
  @spec tolerances() :: %{required(String.t()) => SootDevice.Health.tolerance()}
  def tolerances, do: Map.new(@tolerances, fn {measurement, tol} -> {name(measurement), tol} end)

  defp name(measurement), do: Enum.join(@event ++ [measurement], ".")
end
