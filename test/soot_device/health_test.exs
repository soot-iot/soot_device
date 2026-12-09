defmodule SootDevice.HealthTest do
  use ExUnit.Case, async: true

  alias SootDevice.Health
  alias SootDevice.Health.Source

  defp wait_until(timeout_ms, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        fun.() -> :done
        System.monotonic_time(:millisecond) > deadline -> :timeout
        true -> Process.sleep(250)
      end
    end)
    |> Enum.find(&(&1 in [:done, :timeout]))
    |> then(&assert &1 == :done, "condition not met within #{timeout_ms} ms")
  end

  defp window(timestamp, average, std_dev \\ 0.0, reports \\ 6) do
    %{timestamp: timestamp, average: average, std_dev: std_dev, reports: reports}
  end

  describe "Source.apply_tolerance/4" do
    test "moves every window average by the tolerance, up or down, in a balanced pattern" do
      windows = for index <- 1..5_000, do: window(index * 60, 1000.0)
      out = Source.apply_tolerance(windows, {"m", %{}}, {:relative, 0.1}, 60)

      signs = Enum.map(out, &round((&1.average - 1000.0) / 100.0))
      assert Enum.all?(signs, &(&1 in [-1, 1]))

      # Never the same sign three times running, and any stretch sums to
      # next to nothing: it cannot build up into a drift.
      refute signs
             |> Enum.chunk_every(3, 1, :discard)
             |> Enum.any?(&(Enum.uniq(&1) |> length() == 1))

      sums = Enum.scan(signs, &+/2)
      assert Enum.max(sums) - Enum.min(sums) <= 2

      # No period a seasonal model could learn.
      for period <- [2, 4, 60, 1440] do
        refute signs == Enum.drop(signs, period) ++ Enum.take(signs, period)
        refute Enum.take(signs, 2000) == signs |> Enum.drop(period) |> Enum.take(2000)
      end

      assert Enum.map(out, & &1.timestamp) == Enum.map(windows, & &1.timestamp)
      assert Enum.all?(out, &(&1.reports == 6))
    end

    test "an absolute tolerance does not depend on the value" do
      windows = for index <- 1..100, do: window(index * 60, 0.0)
      out = Source.apply_tolerance(windows, {"m", %{}}, {:absolute, 0.25}, 60)

      assert out |> Enum.map(&abs(&1.average)) |> Enum.uniq() == [0.25]
    end

    test "widens the window's spread so that spread / sqrt(reports) covers the tolerance" do
      [flat] = Source.apply_tolerance([window(60, 1000.0, 0.0, 6)], "m", {:absolute, 10.0}, 60)
      assert_in_delta flat.std_dev, 10.0 * :math.sqrt(6), 1.0e-9

      [noisy] = Source.apply_tolerance([window(60, 1000.0, 30.0, 6)], "m", {:absolute, 10.0}, 60)
      assert_in_delta noisy.std_dev, :math.sqrt(30.0 * 30.0 + 6 * 100.0), 1.0e-9

      [single] = Source.apply_tolerance([window(60, 1000.0, 0.0, 1)], "m", {:absolute, 10.0}, 60)
      assert single.std_dev == 0.0
    end

    test "a window comes back the same at every pass, whatever surrounds it" do
      windows = for index <- 1..120, do: window(index * 60, 500.0)
      all = Source.apply_tolerance(windows, "m", {:relative, 0.05}, 60)
      tail = Source.apply_tolerance(Enum.drop(windows, 40), "m", {:relative, 0.05}, 60)

      assert Enum.drop(all, 40) == tail
    end

    test "a window that is still filling keeps its sign until it is complete" do
      [partial] = Source.apply_tolerance([window(6_000 - 14, 500.0)], "m", {:relative, 0.05}, 60)
      [complete] = Source.apply_tolerance([window(6_000, 500.0)], "m", {:relative, 0.05}, 60)

      assert partial.average == complete.average
    end

    test "metrics do not share the pattern" do
      windows = for index <- 1..50, do: window(index * 60, 500.0)

      refute Source.apply_tolerance(windows, "a", {:relative, 0.05}, 60) ==
               Source.apply_tolerance(windows, "b", {:relative, 0.05}, 60)
    end
  end

  describe "Source.summary_series/3 against Mobius" do
    setup do
      instance = :"health_source_#{System.unique_integer([:positive])}"
      dir = Path.join(System.tmp_dir!(), to_string(instance))

      start_supervised!(
        {Mobius,
         mobius_instance: instance,
         persistence_dir: dir,
         metrics: [
           Telemetry.Metrics.summary("health_source.watched.value"),
           Telemetry.Metrics.summary("health_source.plain.value")
         ]}
      )

      on_exit(fn -> File.rm_rf(dir) end)

      # Mobius scrapes once a second and a window is the difference of
      # two scrapes, so the reports have to span a few of them.
      for value <- [10, 12, 14, 16] do
        :telemetry.execute([:health_source, :watched], %{value: value})
        :telemetry.execute([:health_source, :plain], %{value: value})
        Process.sleep(1_100)
      end

      %{instance: instance}
    end

    test "applies the registered tolerance at the detection resolution only", ctx do
      Source.register(ctx.instance, {1, :minute}, %{
        {"health_source.watched.value", %{}} => {:absolute, 1.0}
      })

      opts = [last: {5, :minute}, mobius_instance: ctx.instance]

      read = fn source, name, resolution ->
        series = source.summary_series(name, %{}, [resolution: resolution] ++ opts)
        {Nx.to_flat_list(series.average), Nx.to_flat_list(series.std_dev)}
      end

      plain = "health_source.plain.value"
      watched = "health_source.watched.value"

      # No tolerance registered: exactly what MobiusSmarts reads itself.
      assert {[_ | _] = averages, std_devs} = read.(MobiusSmarts.Source, plain, {1, :minute})
      assert read.(Source, plain, {1, :minute}) == {averages, std_devs}

      # With one: the averages move, the spreads widen.
      assert {tolerated, widened} = read.(Source, watched, {1, :minute})
      assert length(tolerated) == length(averages)

      for {average, moved} <- Enum.zip(averages, tolerated) do
        assert_in_delta abs(moved - average), 1.0, 1.0e-9
      end

      assert Enum.zip(std_devs, widened) |> Enum.all?(fn {plain, wide} -> wide >= plain end)
      assert widened != std_devs

      # The trend projection reads at another resolution: untouched.
      assert read.(Source, watched, {1, :hour}) == read.(MobiusSmarts.Source, watched, {1, :hour})
    end

    test "an unknown Mobius instance reads as empty" do
      assert Source.summary_series("health_source.watched.value", %{},
               resolution: {1, :minute},
               mobius_instance: :no_such_mobius
             ) == :empty
    end
  end

  describe "a running instance" do
    # MobiusSmarts itself, on a one-second clock, reading a live Mobius
    # through the source: the path a device runs, which the replay
    # tests only mirror.
    @tag timeout: 120_000
    test "a nearly constant gauge is watched under its tolerance, and a real change is found" do
      instance = :"health_live_#{System.unique_integer([:positive])}"
      name = Module.concat(__MODULE__, instance)
      dir = Path.join(System.tmp_dir!(), to_string(instance))
      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!(
        {Mobius,
         mobius_instance: instance,
         persistence_dir: dir,
         metrics: [Telemetry.Metrics.summary("health_live.gauge.value")]}
      )

      level = :atomics.new(1, [])
      :atomics.put(level, 1, 300)

      # A process count: 300, and 301 for a moment every few seconds.
      feeder =
        spawn_link(fn ->
          Stream.iterate(0, &(&1 + 1))
          |> Enum.each(fn tick ->
            blip = if rem(tick, 37) < 3, do: 1, else: 0
            :telemetry.execute([:health_live, :gauge], %{value: :atomics.get(level, 1) + blip})
            Process.sleep(100)
          end)
        end)

      on_exit(fn -> Process.exit(feeder, :kill) end)

      start_supervised!(
        {Health,
         name: name,
         tolerances: %{{"health_live.gauge.value", %{}} => {:relative, 0.05}},
         config: [
           watch: ["health_live.gauge.value"],
           mobius_instance: instance,
           source: Source,
           resolution: {1, :second},
           analysis_window: {2, :minute},
           min_baseline_windows: 15,
           false_alarm_every: {1, :week}
         ]}
      )

      entry = fn -> hd(MobiusSmarts.status(name).metrics) end

      wait_until(40_000, fn -> entry.().detection == :active end)
      assert entry.().detectors == [:jump, :shift, :drift, :changepoint]

      # Ten more seconds of the same: nothing to report.
      Process.sleep(10_000)
      assert MobiusSmarts.status(name).findings == []
      assert MobiusSmarts.status(name).level == :ok

      # A quarter more processes, five times the tolerance.
      :atomics.put(level, 1, 375)
      wait_until(30_000, fn -> MobiusSmarts.status(name).findings != [] end)

      status = MobiusSmarts.status(name)
      assert status.level in [:watch, :degraded]
      assert Enum.all?(status.findings, &(&1.metric == "health_live.gauge.value"))
      assert Enum.any?(status.findings, &(&1.kind in [:jumped, :shifted_up, :drifting_up]))
    end
  end

  describe "explain/2" do
    defp explanation(entry) do
      %{metrics: [%{explanation: text}]} = Health.explain(%{metrics: [entry]}, 60)
      text
    end

    test "active" do
      assert explanation(%{detection: :active, detectors: [:jump, :shift, :drift], learning: nil}) =~
               "compared with its baseline"

      assert explanation(%{detection: :active, detectors: [:departure], learning: nil}) =~
               "exactly constant"
    end

    test "collecting the first windows" do
      learning = %{
        reason: :insufficient,
        windows: 43,
        needed: 60,
        seen: 43,
        stalls: 0,
        eta_s: 1020
      }

      assert explanation(%{detection: :learning, detectors: [], learning: learning}) ==
               "Learning: 43 of 60 windows collected; detection starts in about 17 min if the " <>
                 "metric holds steady."
    end

    test "a count that started again says so, and gives the time as a lower bound" do
      learning = %{reason: :unsettled, windows: 8, needed: 60, seen: 76, stalls: 2, eta_s: 3120}

      assert explanation(%{detection: :learning, detectors: [], learning: learning}) ==
               "Learning: the level changed 8 min ago and the count started again (2 restarts " <>
                 "so far). It needs 60 min without a change, so not before 52 min from now."
    end

    test "trending, unstable, blocked, no data" do
      learning = %{reason: :trending, windows: 70, needed: 60, seen: 90, stalls: 0, eta_s: nil}

      assert explanation(%{detection: :learning, detectors: [], learning: learning}) =~
               "rising or"

      learning = %{reason: :unsettled, windows: 5, needed: 60, seen: 120, stalls: 7, eta_s: nil}

      assert explanation(%{detection: :unstable, detectors: [], learning: learning}) =~
               "changed 7 times and never held for 60 min"

      learning = %{reason: :no_dispersion, windows: 60, needed: 60, seen: 60, stalls: 0}

      assert explanation(%{detection: :blocked, detectors: [], learning: learning}) =~
               "two reports"

      learning = %{reason: :no_data, windows: 0, needed: 60, seen: 0, stalls: 0, eta_s: nil}

      assert explanation(%{detection: :learning, detectors: [], learning: learning}) =~
               "no windows"
    end
  end
end
