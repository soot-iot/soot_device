defmodule SootDevice.DeviceTest do
  @moduledoc """
  A DSL-declared device run end to end against an in-process backend:
  it enrolls with its bootstrap certificate, the contract bundle
  configures the streams, sampled values travel through Mobius into
  Arrow batches, immediate rows are uploaded as reported, and
  MobiusSmarts answers.

  Shadow, commands and actions run over MQTT with nothing about MQTT
  declared in the device: who it is comes from enrollment, the broker
  and every topic from the contract bundle. (The in-memory transport
  here; the real one is covered in soot_device_protocol against
  Mosquitto and against EMQX with the backend's generated ACLs.)
  """
  use ExUnit.Case, async: false

  alias SootDevice.Runtime
  alias SootDeviceProtocol.{Actions, Commands, Contract, Enrollment, MQTT, Shadow, Topics}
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

    shadow do
      on_change(:led, &__MODULE__.set_led/2)
      report(:firmware_version, value: "1.2.3")
      report(:uptime, value: &__MODULE__.uptime/0, every: 50)
    end

    commands do
      handle(:ping, &__MODULE__.ping/2)
    end

    topics do
      on_message(:notices, &__MODULE__.notice/2)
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

    def claim(slot), do: call_action(:claim_config, %{slot: slot})

    def notice(payload, meta) do
      if pid = Process.whereis(:soot_device_e2e_notices),
        do: send(pid, {:notice, payload, meta.topic})
    end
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
    bootstrap = PKI.issue(ca, "/CN=E2E-0001")

    # What a backend publishes: the broker, its commands, actions and
    # shadow (as soot_contracts writes them), and the stream schemas.
    {:ok, backend} =
      Backend.start(
        ca: ca,
        token: "TOKEN",
        bundle: [
          broker: [host: "mqtt.backend.test"],
          commands: [%{name: "ping", payload_format: "opaque", reply: true}],
          actions: [%{name: "claim_config", reply: true}, %{name: "report_fault"}],
          topics: [
            %{pattern: "tenants/:tenant_id/devices/:device_id/events", as: "events", qos: 0},
            %{
              pattern: "tenants/:tenant_id/devices/:device_id/notices",
              as: "notices",
              direction: "inbound"
            },
            %{pattern: "tenants/:tenant_id/news", as: "news", direction: "inbound"}
          ],
          shadow: [
            desired_attributes: ["led", "mode"],
            reported_attributes: ["led", "mode", "firmware_version", "uptime"]
          ],
          streams: [
            %{name: "environment", schema: @environment_schema},
            %{name: "door", schema: @door_schema}
          ]
        ]
      )

    start_supervised!({
      Device,
      # nothing about MQTT but the transport, which stands in for emqtt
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

    # enrolled, and the contract (with its topics) applied
    wait_until(fn -> Commands.Dispatcher.list(Runtime.name(Device, :commands)) == ["ping"] end)
    wait_until(fn -> Shadow.Sync.declaration(Runtime.name(Device, :shadow)) != nil end)
    wait_until(fn -> Actions.list(Runtime.name(Device, :actions)) != [] end)
    wait_until(fn -> Topics.list(Runtime.name(Device, :topics)) != [] end)

    [%{device_id: device_id, tenant_id: tenant_id}] = Backend.devices(backend)

    %{
      ingest: Backend.ingest(backend),
      backend: backend,
      ca: ca,
      mqtt: transport,
      base: "tenants/#{tenant_id}/devices/#{device_id}",
      device_id: device_id,
      tenant_id: tenant_id
    }
  end

  test "the device is who enrollment says, and finds the broker in the contract bundle", ctx do
    assert [%{serial: "E2E-0001"}] = Backend.devices(ctx.backend)
    assert ctx.tenant_id == Backend.tenant_id(ctx.backend)

    %{transport_opts: opts} = :sys.get_state(Runtime.name(Device, :mqtt))

    # the identity the MQTT connection is made with: client id = device
    # id, username = tenant id, the operational certificate
    device_id = ctx.device_id
    tenant_id = ctx.tenant_id

    assert {:ok, %{device_id: ^device_id, tenant_id: ^tenant_id, cert_pem: cert_pem}} =
             Enrollment.read_identity(opts[:storage])

    assert {:ok, %{device_id: device_id, tenant_id: tenant_id}} ==
             SootDeviceProtocol.Identity.from_certificate(cert_pem)

    # no broker is configured anywhere in the device...
    refute Keyword.has_key?(opts, :host)
    assert opts[:trust_pems] == [ctx.ca.cert_pem]

    # ...the emqtt transport takes it from broker.json
    assert {:ok, %{host: "mqtt.backend.test", port: 8883, tls: true}} =
             MQTT.Transport.EMQTT.endpoint(opts)
  end

  test "shadow changes and commands arrive on the bundle's topics", ctx do
    base = ctx.base

    assert TestTransport.subscriptions(ctx.mqtt) ==
             MapSet.new([
               base <> "/shadow/desired",
               base <> "/shadow/delta",
               base <> "/cmd/ping",
               base <> "/actions/claim_config/reply/+",
               base <> "/notices"
             ])

    # on connect the device asked for the desired state
    assert Enum.any?(TestTransport.published(ctx.mqtt), &(&1.topic == base <> "/shadow/get"))

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(base <> "/shadow/desired", ~s({"led":"on","mode":"purple","debug":1}))
    )

    shadow = Runtime.name(Device, :shadow)
    wait_until(fn -> Shadow.Sync.current(shadow)["led"] == "on" end)
    # not a declared desired attribute
    refute Map.has_key?(Shadow.Sync.current(shadow), "debug")

    # the same through the device module
    assert Device.mqtt_connected?()
    assert {:ok, %{"led" => "on"}} = Device.shadow()
    refute SootDevice.mqtt_connected?(SootDevice.Test.NotStarted)
    assert SootDevice.shadow(SootDevice.Test.NotStarted) == {:error, :not_running}

    TestTransport.deliver(ctx.mqtt, MQTT.Message.new(base <> "/shadow/delta", ~s({"led":"dim"})))

    reply_topic = base <> "/cmd/ping/reply/1"

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(base <> "/cmd/ping", "1",
        response_topic: reply_topic,
        correlation_data: "c"
      )
    )

    wait_until(fn ->
      Enum.any?(TestTransport.published(ctx.mqtt), &(&1.topic == reply_topic))
    end)

    assert %MQTT.Message{payload: "pong:1", correlation_data: "c"} =
             Enum.find(TestTransport.published(ctx.mqtt), &(&1.topic == reply_topic))

    # the handler refused "dim"
    assert Shadow.Sync.current(shadow)["led"] == "on"

    assert Enum.any?(TestTransport.published(ctx.mqtt), fn message ->
             message.topic == base <> "/shadow/reported" and message.retain and
               match?(%{"led" => "on", "mode" => "purple"}, Jason.decode!(message.payload))
           end)
  end

  test "call_action/2 calls an action the backend serves", ctx do
    topic = ctx.base <> "/actions/claim_config"
    call = Task.async(fn -> Device.claim(3) end)

    wait_until(fn -> Enum.any?(TestTransport.published(ctx.mqtt), &(&1.topic == topic)) end)
    request = Enum.find(TestTransport.published(ctx.mqtt), &(&1.topic == topic))

    assert Jason.decode!(request.payload) == %{"slot" => 3}
    assert request.response_topic == topic <> "/reply/" <> request.correlation_data

    # what AshMqtt.Runtime.Listener answers
    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(request.response_topic, ~s({"ok":true,"result":{"config":"cfg-3"}}),
        correlation_data: request.correlation_data
      )
    )

    assert {:ok, %{"config" => "cfg-3"}} = Task.await(call)

    assert :ok = Device.call_action(:report_fault, %{code: 7})
    assert {:error, :unknown_action} = Device.call_action(:nope)
    assert {:error, :timeout} = Device.call_action(:claim_config, %{slot: 1}, timeout: 50)

    # a device that is not running has no actions
    assert {:error, :not_running} = SootDevice.call_action(SootDevice.Test.TestDevice, :x)
  end

  test "plain topics of the bundle: publish and subscribe by name", ctx do
    Process.register(self(), :soot_device_e2e_notices)
    notices = ctx.base <> "/notices"

    # the handler of the topics block
    TestTransport.deliver(ctx.mqtt, MQTT.Message.new(notices, ~s({"text":"hello"})))
    assert_receive {:notice, %{"text" => "hello"}, ^notices}

    # outbound, with the declared qos
    assert :ok = Device.publish(:events, %{door: "open"})

    assert %MQTT.Message{qos: 0, retain: false, payload: payload} =
             Enum.find(TestTransport.published(ctx.mqtt), &(&1.topic == ctx.base <> "/events"))

    assert Jason.decode!(payload) == %{"door" => "open"}

    # a handler added while running
    test = self()
    news = "tenants/#{ctx.tenant_id}/news"
    assert :ok = Device.subscribe(:news, fn payload, _meta -> send(test, {:news, payload}) end)
    assert news in TestTransport.subscriptions(ctx.mqtt)
    TestTransport.deliver(ctx.mqtt, MQTT.Message.new(news, ~s({"n":1})))
    assert_receive {:news, %{"n" => 1}}
    assert :ok = Device.unsubscribe(:news)
    refute news in TestTransport.subscriptions(ctx.mqtt)

    # only what the bundle declares, in the declared direction
    assert {:error, :unknown_topic} = Device.publish(:anything, %{})
    assert {:error, :unknown_topic} = Device.subscribe(:anything, fn _, _ -> :ok end)
    assert {:error, {:not_publishable, :inbound}} = Device.publish(:notices, %{})

    assert {:error, {:not_subscribable, :outbound}} =
             Device.subscribe(:events, fn _, _ -> :ok end)

    # a device that is not running has no topics
    assert {:error, :not_running} = SootDevice.publish(SootDevice.Test.TestDevice, :events, %{})
  end

  test "a new contract bundle moves the subscriptions", ctx do
    Backend.put_bundle(ctx.backend,
      commands: [%{name: "ping", topic: "t/:tenant_id/d/:device_id/ping"}],
      actions: []
    )

    assert {:ok, :updated} = Contract.Refresh.refresh(Runtime.name(Device, :contract))

    wait_until(fn ->
      TestTransport.subscriptions(ctx.mqtt) ==
        MapSet.new([
          ctx.base <> "/shadow/desired",
          ctx.base <> "/shadow/delta",
          ctx.base <> "/notices",
          "t/#{ctx.tenant_id}/d/#{ctx.device_id}/ping"
        ])
    end)

    assert {:error, :unknown_action} = Device.call_action(:claim_config, %{slot: 1})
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
    assert Enum.all?(metrics, &(is_binary(&1.explanation) and &1.detection == :learning))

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
