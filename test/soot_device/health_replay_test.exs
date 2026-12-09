defmodule SootDevice.HealthReplayTest do
  # The self-metrics of an idle Raspberry Pi 3 A+, recorded for the 190
  # minutes from boot (test/fixtures/health/rpi3a_idle.csv), replayed through MobiusSmarts
  # as a device with the default `health` configuration watches them.
  #
  # The owner's observation on that device was that the watched metrics
  # sat in `detection: :learning` with a count that kept starting again.
  # The first group of tests reproduces that from the recording; the
  # rest show what the default tolerances change, and that they have
  # not made the detectors blind.
  use ExUnit.Case, async: true

  alias SootDevice.Test.HealthReplay

  defmodule Device do
    @moduledoc false
    use SootDevice,
      contract_url: "https://soot.example.com/.well-known/soot/contract",
      enroll_url: "https://soot.example.com/enroll",
      serial: "HEALTH-REPLAY"
  end

  @fixture "rpi3a_idle.csv"
  # BEAM start of the recorded boot (see the fixture's header).
  @boot 1_796_844_432

  @memory "soot_device.vm.memory_kb"
  @processes "soot_device.vm.process_count"
  @run_queue "soot_device.vm.run_queue"

  defp windows(metric), do: HealthReplay.windows(@fixture, metric)
  defp minutes(count), do: @boot + count * 60
  defp entry(result), do: hd(result.status.metrics)

  # Change the recorded windows from `from` minutes after boot on.
  # `fun` gets the window and the number of minutes since `from`.
  defp inject(windows, from, fun) do
    Enum.map(windows, fn window ->
      since = div(window.timestamp - minutes(from), 60)
      if since > 0, do: fun.(window, since), else: window
    end)
  end

  # The tolerance pattern depends on the window's time. Replaying the
  # same data a few whole days later runs it under other stretches of
  # the pattern, so a result does not hang on one lucky alignment.
  @shifts [0, 86_400, 3 * 86_400 + 3_600, 11 * 86_400 + 43_200, 100 * 86_400 + 60]

  describe "the recording as MobiusSmarts reads it on its own (what the owner saw)" do
    test "the first hour is spent collecting windows, for every metric" do
      # 43.9 minutes after boot the device reported, for all three,
      # `reason: :insufficient, windows: 43, seen: 43, needed: 60, eta_s: 1020`.
      for metric <- [@memory, @processes, @run_queue] do
        result =
          HealthReplay.run(Device, metric, windows(metric), tolerance: false, until: minutes(44))

        assert entry(result).learning == %{
                 reason: :insufficient,
                 windows: 43,
                 stalls: 0,
                 seen: 43,
                 needed: 60,
                 eta_s: 1020
               }
      end
    end

    test "memory: the count starts again and again, and no baseline is fitted" do
      # 76.9 minutes after boot the device reported
      # `reason: :unsettled, windows: 8, stalls: 2, seen: 76, needed: 60`.
      result =
        HealthReplay.run(Device, @memory, windows(@memory), tolerance: false, until: minutes(77))

      assert result.baseline == nil

      # The replay arrives at the same numbers.
      assert %{detection: :learning, detectors: [:changepoint], learning: learning} =
               entry(result)

      assert learning == %{
               reason: :unsettled,
               windows: 8,
               stalls: 2,
               seen: 76,
               needed: 60,
               eta_s: 3120
             }

      # It goes on like that for three hours: by then MobiusSmarts has
      # given up estimating (`:unstable`).
      result =
        HealthReplay.run(Device, @memory, windows(@memory), tolerance: false, until: minutes(173))

      assert result.baseline == nil
      assert %{detection: :unstable, learning: %{stalls: stalls, eta_s: nil}} = entry(result)
      assert stalls >= 8

      # In the 174th minute, after an hour in which nobody had logged
      # in, a baseline is fitted (the device fitted the same one): on a
      # noise of 0.4 % of the level, for a metric that moves by 5 % when
      # a process is collected.
      result = HealthReplay.run(Device, @memory, windows(@memory), tolerance: false)

      assert_in_delta result.baseline.target, 49_842, 1
      assert_in_delta result.baseline.sigma_avg, 195.1, 0.1

      # A minute later memory fell by 3 MB (an SSH session had just
      # ended). Sixteen minutes on, the device reported `jumped`,
      # `wobbling` ("erratic, a pre-failure signature") and
      # `drifting_down` for it, all critical. So does the replay.
      raised = HealthReplay.conditions(result)
      assert :jumped in raised
      assert :wobbling in raised
      assert :drifting_down in raised
      assert result.status.level == :degraded
    end

    test "process count: one more process is a change of level" do
      # The count was 299 with the odd blip for an hour, then 300. The
      # device reported `windows: 10, stalls: 5, seen: 76, eta_s: 3000`
      # at 76.9 minutes; the replay passes once a minute on the minute
      # and counts one restart fewer.
      result =
        HealthReplay.run(Device, @processes, windows(@processes),
          tolerance: false,
          until: minutes(77)
        )

      assert result.baseline == nil

      assert %{reason: :unsettled, windows: 10, stalls: 4, seen: 76, needed: 60, eta_s: 3000} =
               entry(result).learning
    end

    test "run queue: constant at zero, which is the one case that fits" do
      result =
        HealthReplay.run(Device, @run_queue, windows(@run_queue),
          tolerance: false,
          until: minutes(77)
        )

      assert %{degenerate: true, target: +0.0} = result.baseline
      assert entry(result).detectors == [:departure, :changepoint]
    end
  end

  describe "with the default tolerances" do
    test "process count and run queue are watched an hour after boot" do
      for metric <- [@processes, @run_queue], shift <- @shifts do
        early =
          HealthReplay.run(Device, metric, windows(metric), shift: shift, until: minutes(59))

        refute HealthReplay.active?(early)

        result =
          HealthReplay.run(Device, metric, windows(metric), shift: shift, until: minutes(61))

        assert HealthReplay.active?(result), "#{metric}, shifted #{shift} s"
        assert entry(result).detectors == [:jump, :shift, :drift, :changepoint]
      end
    end

    test "memory is watched once it has levelled off after boot, within two and a half hours" do
      # BEAM memory climbed from 31 to 52 MB in the first 50 minutes of
      # the recorded boot and fell back twice before it stayed near 50.
      fitted =
        for shift <- @shifts do
          result = HealthReplay.run(Device, @memory, windows(@memory), shift: shift)
          assert HealthReplay.active?(result), "shifted #{shift} s"
          div(result.baseline.fitted_at - shift - @boot, 60)
        end

      assert Enum.min(fitted) >= 60
      assert Enum.max(fitted) <= 140
    end

    test "nothing is reported over the whole recording" do
      # Boot, the operator's SSH sessions, uploads every 5 and 15 minutes.
      for metric <- [@memory, @processes, @run_queue], shift <- @shifts do
        result = HealthReplay.run(Device, metric, windows(metric), shift: shift)

        assert HealthReplay.conditions(result) == [], "#{metric}, shifted #{shift} s"
        assert result.status.level == :ok
      end
    end

    test "without them, the same recording ends with the device degraded over one process" do
      # What the device itself reported 175 minutes after boot: `level:
      # :degraded`, `drifting_up` on the process count, critical, since
      # the 80th minute. The baseline had been fitted on 299 processes
      # give or take half a process; then there were 300.
      result = HealthReplay.run(Device, @processes, windows(@processes), tolerance: false)

      assert_in_delta result.baseline.target, 299.37, 0.01
      assert_in_delta result.baseline.sigma_avg, 0.496, 0.001
      assert [%{kind: :drifting_up, severity: :critical}] = result.findings
      assert result.status.level == :degraded
    end
  end

  describe "a real change is still found (injected into the recording, after 140 minutes)" do
    # Every case has to be raised under each alignment of the pattern.
    defp assert_found(metric, windows, kinds) do
      for shift <- @shifts do
        result = HealthReplay.run(Device, metric, windows, shift: shift)
        raised = HealthReplay.conditions(result)

        assert Enum.any?(kinds, &(&1 in raised)),
               "#{metric}, shifted #{shift} s: raised #{inspect(raised)}"

        assert result.status.level in [:watch, :degraded]
      end
    end

    defp refute_found(metric, windows) do
      for shift <- @shifts do
        result = HealthReplay.run(Device, metric, windows, shift: shift)
        assert HealthReplay.conditions(result) == [], "#{metric}, shifted #{shift} s"
      end
    end

    test "a memory leak of half a megabyte a minute" do
      leaking = inject(windows(@memory), 140, &%{&1 | average: &1.average + 500.0 * &2})
      assert_found(@memory, leaking, [:drifting_up, :shifted_up])
    end

    test "memory 15 % up" do
      grown =
        inject(windows(@memory), 140, fn window, _ ->
          %{window | average: window.average * 1.15}
        end)

      assert_found(@memory, grown, [:drifting_up, :shifted_up])
    end

    test "a process leak of two a minute, and fifty more processes at once" do
      leaking = inject(windows(@processes), 140, &%{&1 | average: &1.average + 2.0 * &2})
      assert_found(@processes, leaking, [:drifting_up, :shifted_up])

      more =
        inject(windows(@processes), 140, fn window, _ ->
          %{window | average: window.average + 50}
        end)

      assert_found(@processes, more, [:jumped])
    end

    test "ten more processes for ten minutes, an SSH session's worth, are not reported" do
      session =
        inject(windows(@processes), 140, fn window, since ->
          if since <= 10, do: %{window | average: window.average + 10}, else: window
        end)

      refute_found(@processes, session)
    end

    test "a run queue of two, and of a half" do
      busy =
        inject(windows(@run_queue), 140, fn window, _ ->
          %{window | average: 2.0, std_dev: 1.0}
        end)

      assert_found(@run_queue, busy, [:jumped])

      half =
        inject(windows(@run_queue), 140, fn window, _ ->
          %{window | average: 0.5, std_dev: 0.55}
        end)

      assert_found(@run_queue, half, [:drifting_up, :shifted_up])
    end

    test "one runnable process seen once a minute for twenty minutes is not reported" do
      ticking =
        inject(windows(@run_queue), 140, fn window, since ->
          if since <= 20, do: %{window | average: 1 / 6, std_dev: 0.41}, else: window
        end)

      refute_found(@run_queue, ticking)
    end
  end

  describe "across a restart" do
    # MobiusSmarts starts with no baselines and reads the history Mobius
    # kept: `from:` is the moment it starts, with the windows before it
    # already there.
    test "with the history intact the baseline is back at the first pass" do
      result =
        HealthReplay.run(Device, @processes, windows(@processes),
          from: minutes(150),
          until: minutes(151)
        )

      assert HealthReplay.active?(result)
    end

    test "after more than three minutes away, learning starts from nothing" do
      # A power cut at 145 minutes, back at 150: five windows are missing.
      history = Enum.reject(windows(@processes), &(&1.timestamp in minutes(145)..minutes(150)))

      result =
        HealthReplay.run(Device, @processes, history, from: minutes(150), until: minutes(160))

      refute HealthReplay.active?(result)
      assert %{reason: :insufficient, needed: 60, windows: collected} = entry(result).learning
      assert collected <= 10

      # And an hour after coming back it is watched again.
      later = Enum.reject(windows(@processes), &(&1.timestamp in minutes(105)..minutes(110)))

      result =
        HealthReplay.run(Device, @processes, later, from: minutes(110), until: minutes(172))

      assert HealthReplay.active?(result)
    end
  end
end
