defmodule SootDevice.DeviceTest do
  @moduledoc """
  A DSL-declared device run end to end against an in-process backend:
  it enrolls with its bootstrap certificate, the contract bundle
  configures the streams, sampled values travel through Mobius into
  Arrow batches, immediate rows are uploaded as reported, shadow and
  commands run over MQTT (the in-memory transport here; the real one is
  covered in soot_device_protocol against a broker) and MobiusSmarts
  answers.
  """
  use ExUnit.Case, async: false

  alias SootDevice.Runtime
  alias SootDeviceProtocol.{Enrollment, MQTT, Shadow}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.{Backend, Ingest, PKI, PlugHTTP}

  defmodule Device do
    use SootDevice,
      contract_url: "https://backend.test/.well-known/soot/contract",
      enroll_url: "https://backend.test/enroll",
      serial: "E2E-0001"

    identity do
      operational_storage(:memory)
    end

    mqtt do
      host("mqtt.backend.test")
    end

    shadow do
      on_change(:led, &__MODULE__.set_led/2)
      report(:firmware_version, value: "1.2.3")
      report(:uptime, value: &__MODULE__.uptime/0, every: 50)
    end

    commands do
      handle(:ping, &__MODULE__.ping/2)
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
    def set_led(value, _meta) when value in ["on", "off"], do: :ok
    def set_led(_value, _meta), do: {:error, :unsupported}
    def ping(payload, _meta), do: {:reply, "pong:" <> payload}
  end

  @environment_schema %{
    name: "environment",
    fields: [
      %{name: "ts", type: "timestamp_us", required: true},
      %{name: "ingest_ts", type: "timestamp_us", server_set: true},
      %{name: "device_id", type: "string", dictionary: true, required: true, server_set: true},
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
      %{name: "device_id", type: "string", dictionary: true, required: true, server_set: true},
      %{name: "sequence", type: "uint64", monotonic: true},
      %{name: "open", type: "bool", required: true}
    ]
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    ca = PKI.build_ca()
    bootstrap = PKI.issue(ca, "/CN=bootstrap")

    {:ok, backend} =
      Backend.start(
        ca: ca,
        token: "TOKEN",
        streams: [
          %{name: "environment", schema: @environment_schema},
          %{name: "door", schema: @door_schema}
        ]
      )

    start_supervised!({
      Device,
      # the block's host and trust stay; only the transport is swapped
      enrollment_token: "TOKEN",
      enrollment: [bootstrap_cert: bootstrap.cert_pem, bootstrap_key: bootstrap.key_pem],
      trust_pems: [ca.cert_pem],
      http_client: PlugHTTP,
      http_opts: [plug: {Backend, backend: backend}],
      mqtt: [transport: TestTransport, transport_opts: [notify: self()]],
      mobius: [persistence_dir: tmp_dir],
      telemetry: [tick_interval_ms: 100, settle_s: 1]
    })

    assert_receive {:test_transport_connected, transport}, 5_000
    %{ingest: Backend.ingest(backend), backend: backend, ca: ca, mqtt: transport}
  end

  test "the device enrolls and MQTT is configured from the mqtt block", ctx do
    wait_until(fn -> Enrollment.enrolled?(Runtime.name(Device, :enrollment)) end)
    assert Backend.enrolled(ctx.backend) == ["E2E-0001"]

    %{transport_opts: opts} = :sys.get_state(Runtime.name(Device, :mqtt))
    assert opts[:host] == "mqtt.backend.test"
    assert opts[:port] == 8883
    assert opts[:trust_pems] == [ctx.ca.cert_pem]
    # where the emqtt transport reads the enrolled certificate from
    assert {:ok, %{device_id: "E2E-0001"}} = Enrollment.read_identity(opts[:storage])
  end

  test "shadow changes and commands arrive over MQTT", ctx do
    base = "tenants/_/devices/E2E-0001"

    assert MapSet.subset?(
             MapSet.new([
               base <> "/shadow/desired",
               base <> "/shadow/delta",
               base <> "/cmd/ping"
             ]),
             TestTransport.subscriptions(ctx.mqtt)
           )

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(base <> "/shadow/desired", ~s({"led":"on","mode":"purple"}))
    )

    shadow = Runtime.name(Device, :shadow)
    wait_until(fn -> Shadow.Sync.current(shadow)["led"] == "on" end)

    TestTransport.deliver(ctx.mqtt, MQTT.Message.new(base <> "/shadow/delta", ~s({"led":"dim"})))

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(base <> "/cmd/ping", "1",
        response_topic: "replies/1",
        correlation_data: "c"
      )
    )

    wait_until(fn ->
      Enum.any?(TestTransport.published(ctx.mqtt), &(&1.topic == "replies/1"))
    end)

    assert %MQTT.Message{payload: "pong:1", correlation_data: "c"} =
             Enum.find(TestTransport.published(ctx.mqtt), &(&1.topic == "replies/1"))

    # the handler refused "dim"
    assert Shadow.Sync.current(shadow)["led"] == "on"

    assert Enum.any?(TestTransport.published(ctx.mqtt), fn message ->
             message.topic == base <> "/shadow/reported" and
               match?(%{"led" => "on"}, Jason.decode!(message.payload))
           end)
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

    # device_id is server_set in the schema: the device does not send it
    assert Enum.all?(rows, fn row ->
             not is_map_key(row, "device_id") and row["site"] == "lab" and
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
             %{"open" => true, "sequence" => 1, "ts" => ts},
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
