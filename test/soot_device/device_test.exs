defmodule SootDevice.DeviceTest do
  @moduledoc """
  A DSL-declared device run end to end against an in-process backend:
  the contract bundle configures the streams, sampled values travel
  through Mobius into Arrow batches, immediate rows are uploaded as
  reported, shadow reports are pushed and MobiusSmarts answers.
  """
  use ExUnit.Case, async: false

  alias SootDevice.Runtime
  alias SootDevice.Test.Backend
  alias SootDeviceProtocol.Shadow
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.{Ingest, PKI, PlugHTTP}

  defmodule Device do
    use SootDevice,
      contract_url: "https://backend.test/.well-known/soot/contract",
      enroll_url: "https://backend.test/enroll",
      serial: "E2E-0001"

    identity do
      operational_storage(:memory)
    end

    shadow do
      report(:firmware_version, value: "1.2.3")
      report(:uptime, value: &__MODULE__.uptime/0, every: 50)
    end

    telemetry do
      stream :environment do
        report(:batch, every: {1, :second}, resolution: {1, :second})
        metric(:temperature_c, :last_value)
        metric(:readings, :counter)
        metric(:humidity, :summary)
        constant(:site, "lab")
        sample(interval: 100, source: &__MODULE__.read_environment/0)
      end

      stream :door do
        report(:immediate)
        metric(:opened, :counter, "e2e.door.opened")
      end
    end

    mobius do
      instance(:soot_device_e2e)
      autosave_interval(nil)
      self_metrics_interval({1, :second})
    end

    def read_environment, do: %{temperature_c: 21.5, humidity: 40, readings: 1}
    def uptime, do: System.monotonic_time(:millisecond)
  end

  @environment_schema %{
    name: "environment",
    fields: [
      %{name: "ts", type: "timestamp_us", required: true},
      %{name: "ingest_ts", type: "timestamp_us", server_set: true},
      %{name: "device_id", type: "string", dictionary: true},
      %{name: "site", type: "string", dictionary: true},
      %{name: "sequence", type: "uint64", monotonic: true},
      %{name: "temperature_c", type: "float32"},
      %{name: "humidity", type: "float32"},
      %{name: "readings", type: "uint32"}
    ]
  }

  @door_schema %{
    name: "door",
    fields: [
      %{name: "ts", type: "timestamp_us", required: true},
      %{name: "device_id", type: "string", dictionary: true},
      %{name: "sequence", type: "uint64", monotonic: true},
      %{name: "open", type: "bool", required: true}
    ]
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    ca = PKI.build_ca()

    bundle =
      PKI.build_bundle(ca,
        streams: [
          %{name: "environment", fingerprint: "fp-environment", schema: @environment_schema},
          %{name: "door", fingerprint: "fp-door", schema: @door_schema}
        ]
      )

    {:ok, ingest} = Ingest.start()
    {:ok, bundle_agent} = Agent.start_link(fn -> bundle end)

    start_supervised!(
      {Device,
       auto_enroll: false,
       trust_pems: [ca.cert_pem],
       http_client: PlugHTTP,
       http_opts: [plug: {Backend, ingest: ingest, bundle: bundle_agent}],
       mqtt: [transport: SootDeviceProtocol.MQTT.Transport.Test, transport_opts: []],
       mobius: [persistence_dir: tmp_dir],
       telemetry: [tick_interval_ms: 100, settle_s: 1]}
    )

    %{ingest: ingest}
  end

  defp rows(ingest, stream) do
    ingest
    |> Ingest.accepted()
    |> Enum.filter(&(&1.stream == stream))
    |> Enum.flat_map(&Ingest.rows/1)
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(100) && wait_until(fun, attempts - 1)
    end
  end

  test "sampled values are batched out of Mobius as Arrow rows under the contract's fingerprint",
       %{ingest: ingest} do
    wait_until(fn -> length(rows(ingest, "environment")) >= 2 end)

    batches = Enum.filter(Ingest.accepted(ingest), &(&1.stream == "environment"))

    assert Enum.all?(batches, fn batch ->
             {"x-schema-fingerprint", "fp-environment"} in batch.headers and
               {"content-type", "application/vnd.apache.arrow.stream"} in batch.headers
           end)

    rows = rows(ingest, "environment")

    assert Enum.all?(rows, fn row ->
             row["device_id"] == "E2E-0001" and row["site"] == "lab" and
               row["temperature_c"] == 21.5 and rem(row["ts"], 1_000_000) == 0
           end)

    # One row per one-second window, in order, numbered without gaps.
    timestamps = Enum.map(rows, & &1["ts"])
    assert timestamps == Enum.sort(Enum.uniq(timestamps))
    assert Enum.map(rows, & &1["sequence"]) == Enum.to_list(1..length(rows))

    # Ten samples a second: every full window counted some and averaged 40.
    assert Enum.any?(rows, &(&1["readings"] >= 5))
    assert Enum.any?(rows, &(&1["humidity"] == 40.0))
  end

  test "an immediate row is uploaded when reported, and its metric lands in Mobius", %{
    ingest: ingest
  } do
    wait_until(fn ->
      Pipeline.stats(Runtime.name(Device, :telemetry)).streams["door"].contract?
    end)

    :telemetry.execute([:e2e, :door], %{opened: 1})
    assert {:ok, 1} = Device.report(:door, %{open: true})
    assert {:ok, 2} = Device.report(:door, %{open: false})

    wait_until(fn -> length(rows(ingest, "door")) == 2 end)

    assert [
             %{"open" => true, "device_id" => "E2E-0001", "sequence" => 1, "ts" => ts},
             %{"open" => false, "sequence" => 2}
           ] = rows(ingest, "door")

    assert_in_delta ts, System.system_time(:microsecond), 10_000_000

    assert {:error, {:missing_required, %{field: "open"}}} = Device.report(:door, %{})
    assert {:error, :batch_stream} = Device.report(:environment, %{temperature_c: 1.0})
    assert {:error, :unknown_stream} = Device.report(:nope, %{})
    assert {:error, :unknown_stream} = Device.measure(:nope, %{})
    assert :ok = Device.measure(:environment, %{temperature_c: 30.0})

    wait_until(fn ->
      match?(
        {:ok, [_ | _]},
        Mobius.Data.metrics("e2e.door.opened", :counter, %{},
          mobius_instance: :soot_device_e2e,
          last: 60
        )
      )
    end)
  end

  test "self-metrics are recorded and health status is available" do
    assert {:ok, %{level: level, metrics: metrics}} = Device.health()
    assert level in [:ok, :watch, :degraded, :critical]

    assert Enum.map(metrics, & &1.metric) |> Enum.sort() ==
             [
               "soot_device.vm.memory_kb",
               "soot_device.vm.process_count",
               "soot_device.vm.run_queue"
             ]

    wait_until(fn ->
      match?(
        {:ok, [_ | _]},
        Mobius.Data.summary_windows("soot_device.vm.memory_kb", %{},
          mobius_instance: :soot_device_e2e,
          last: 60
        )
      )
    end)

    assert {:error, :not_running} = SootDevice.health(SootDevice.Test.TestDevice)
  end

  test "shadow report declarations are pushed, periodic ones repeatedly" do
    shadow = Runtime.name(Device, :shadow)

    wait_until(fn -> Map.has_key?(Shadow.Sync.current(shadow), "uptime") end)
    assert %{"firmware_version" => "1.2.3", "uptime" => first} = Shadow.Sync.current(shadow)

    wait_until(fn -> Shadow.Sync.current(shadow)["uptime"] > first end)
  end
end
