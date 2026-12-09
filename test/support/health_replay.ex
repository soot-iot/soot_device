defmodule SootDevice.Test.HealthReplay do
  @moduledoc """
  Replays recorded Mobius summary windows through MobiusSmarts the way
  a device's health detection would see them, with a virtual clock.

  The stepping is MobiusSmarts' own replay harness
  (`deps/mobius_smarts/test/support/replay.ex`, loaded by
  `test_helper.exs`), which mirrors its Watcher tick against a real
  Board. What this module adds is the device's side: the configuration
  comes from `SootDevice.Runtime.health_config/1` and the windows pass
  through `SootDevice.Health.Source.apply_tolerance/4` with the
  device's tolerances, as they do on a device.
  """

  @compile {:no_warn_undefined, MobiusSmarts.Replay}

  alias SootDevice.Health.Source
  alias SootDevice.Runtime

  @fixtures Path.expand("../fixtures/health", __DIR__)

  @type window :: %{
          timestamp: integer(),
          average: float(),
          std_dev: float(),
          reports: pos_integer()
        }

  @doc "The recorded one-minute windows of `metric` in fixture `file`, oldest first."
  @spec windows(String.t(), String.t()) :: [window()]
  def windows(file, metric) do
    for line <- File.stream!(Path.join(@fixtures, file)),
        [^metric, timestamp, average, std_dev, reports] <- [String.split(String.trim(line), ",")] do
      %{
        timestamp: String.to_integer(timestamp),
        average: String.to_float(average),
        std_dev: String.to_float(std_dev),
        reports: String.to_integer(reports)
      }
    end
  end

  @doc """
  Replay `windows` of `metric` as `device` would watch it, one pass per
  window, and return the harness result (`:baseline`, `:status`,
  `:raised`, `:cleared`, `:findings`, `:events`).

  Options:

    * `:from` — pass for the first time one window after this unix
      time, with the windows before it already in the history: a device
      that has just started (default: the first window).
    * `:until` — stop at this unix time (default: the last window).
    * `:tolerance` — `false` replays the raw windows; default is the
      device's tolerance for the metric.
    * `:shift` — move every window by this many seconds first. The
      tolerance noise depends on the window's time, so a shift gives a
      different draw of it over the same data.
    * `:config` — MobiusSmarts config keys to override.
  """
  @spec run(module(), String.t(), [window()], keyword()) :: map()
  def run(device, metric, windows, opts \\ []) do
    config = Runtime.health_config(device)
    resolution_s = MobiusSmarts.Config.seconds(config[:resolution])
    shift = Keyword.get(opts, :shift, 0)

    windows =
      windows
      |> Enum.map(&%{&1 | timestamp: &1.timestamp + shift})
      |> tolerate(device, metric, resolution_s, Keyword.get(opts, :tolerance, true))

    # The harness watches one metric it calls "synthetic". The other
    # watch entries only have to be there: the thresholds depend on how
    # many metrics share the false-alarm budget.
    others = for index <- 2..length(config[:watch])//1, do: "other_#{index}"

    replay_config =
      config
      |> Keyword.drop([:mobius_instance, :source])
      |> Keyword.put(:watch, ["synthetic" | others])
      |> Keyword.merge(Keyword.get(opts, :config, []))

    times = for key <- [:from, :until], time = opts[key], do: {key, time + shift}

    MobiusSmarts.Replay.run(windows, [config: replay_config] ++ times)
  end

  defp tolerate(windows, _device, _metric, _resolution_s, false), do: windows

  defp tolerate(windows, device, metric, resolution_s, true) do
    case Runtime.health_tolerances(device) do
      %{{^metric, %{}} => tolerance} ->
        Source.apply_tolerance(windows, {metric, %{}}, tolerance, resolution_s)

      _none ->
        windows
    end
  end

  @doc "Whether the replayed metric ended with a fitted baseline."
  @spec active?(map()) :: boolean()
  def active?(result), do: result.baseline != nil

  @doc "The kinds of the conditions (not observations) raised during the replay, in order."
  @spec conditions(map()) :: [atom()]
  def conditions(result),
    do: for(%{class: :condition} = finding <- result.raised, do: finding.kind)
end
