defmodule SootDevice.SamplerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDevice.{Sampler, SelfMetrics}

  defp attach(event) do
    test = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      event,
      fn event, measurements, metadata, _ ->
        send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  test "calls the source on the interval and emits its numeric values" do
    event = [:sampler_test, :repeat]
    attach(event)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    source = fn ->
      %{n: Agent.get_and_update(counter, &{&1 + 1, &1 + 1}), label: "not numeric", ok: true}
    end

    start_supervised!({Sampler, event: event, source: source, interval: 20, stream: "s"})

    assert_receive {:event, ^event, %{n: 1} = first, %{stream: "s"}}
    assert Map.keys(first) == [:n]
    assert_receive {:event, ^event, %{n: 2}, _}
    assert_receive {:event, ^event, %{n: 3}, _}
  end

  test "a failing source is logged and the schedule continues" do
    event = [:sampler_test, :flaky]
    attach(event)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    source = fn ->
      case Agent.get_and_update(counter, &{&1 + 1, &1 + 1}) do
        1 -> raise "sensor unplugged"
        2 -> :not_a_map
        3 -> exit(:timeout)
        n -> %{n: n}
      end
    end

    log =
      capture_log(fn ->
        start_supervised!({Sampler, event: event, source: source, interval: 10})
        assert_receive {:event, ^event, %{n: 4}, _}, 1_000
      end)

    assert log =~ "sensor unplugged"
    assert log =~ "expected a map"
  end

  test "an empty or non-numeric sample emits nothing" do
    event = [:sampler_test, :empty]
    attach(event)

    assert :ok = Sampler.emit(event, %{})
    assert :ok = Sampler.emit(event, %{state: "open"})
    refute_received {:event, ^event, _, _}
  end

  test "the self-metrics are integers, each registered as a summary metric" do
    measurements = SelfMetrics.measure()

    assert Map.keys(measurements) |> Enum.sort() ==
             [:atom_count, :memory_kb, :port_count, :process_count, :run_queue]

    assert Enum.all?(Map.values(measurements), &(is_integer(&1) and &1 >= 0))
    assert measurements.memory_kb > 0

    names = Enum.map(SelfMetrics.metrics(), &Enum.join(&1.name, "."))
    assert "soot_device.vm.memory_kb" in names
    assert Enum.all?(SelfMetrics.metrics(), &match?(%Telemetry.Metrics.Summary{}, &1))
    assert Enum.all?(SelfMetrics.watched(), &(&1 in names))
  end
end
