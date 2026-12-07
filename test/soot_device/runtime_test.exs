defmodule SootDevice.RuntimeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDevice.{Runtime, Sampler, SelfMetrics, ShadowReporter}
  alias SootDevice.Test.TestDevice
  alias SootDeviceProtocol.{Commands, Contract, Enrollment, MQTT, Shadow}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Telemetry.Pipeline

  @mqtt [mqtt: [transport: TestTransport, transport_opts: []]]

  defp specs(extra \\ []),
    do: Runtime.child_specs(TestDevice, [enrollment_token: "TOKEN"] ++ extra)

  defp ids(specs), do: Enum.map(specs, & &1.id)

  defp opts_of(specs, id) do
    %{start: {_mod, :start_link, [opts]}} = Enum.find(specs, &(&1.id == id))
    opts
  end

  test "child_spec/2 returns a supervisor child spec" do
    spec = Runtime.child_spec(TestDevice, enrollment_token: "TOKEN")
    assert spec.id == TestDevice
    assert spec.type == :supervisor
  end

  test "child_specs/2 lists Mobius first, the protocol components, samplers, and MobiusSmarts last" do
    assert ids(specs(@mqtt)) == [
             Mobius,
             Enrollment,
             MQTT.Client,
             Contract.Refresh,
             Shadow.Sync,
             Commands.Dispatcher,
             Pipeline,
             ShadowReporter,
             {Sampler, :environment},
             {Sampler, SelfMetrics},
             MobiusSmarts
           ]
  end

  test "without an MQTT broker, shadow and commands are left out with a warning" do
    log =
      capture_log(fn ->
        assert ids(specs()) == [
                 Mobius,
                 Enrollment,
                 Contract.Refresh,
                 Pipeline,
                 {Sampler, :environment},
                 {Sampler, SelfMetrics},
                 MobiusSmarts
               ]
      end)

    assert log =~ "declares shadow but has no MQTT broker"
    assert log =~ "declares commands but has no MQTT broker"
  end

  test "shadow and commands options come from the DSL" do
    specs = specs(@mqtt)

    shadow = opts_of(specs, Shadow.Sync)
    assert shadow[:handlers][:led]
    assert shadow[:base_topic] == "tenants/_/devices/ACME-WIDGET-0001-000001/shadow"
    assert shadow[:mqtt_client] == Runtime.name(TestDevice, :mqtt)

    commands = opts_of(specs, Commands.Dispatcher)
    assert Enum.map(commands[:commands], & &1.name) == ["reboot", "read_config"]

    reporter = opts_of(specs, ShadowReporter)
    assert reporter[:shadow] == Runtime.name(TestDevice, :shadow)

    assert [%{key: :firmware_version, value: "0.4.2", every: nil}, %{key: :uptime, every: 60_000}] =
             reporter[:reports]
  end

  test "Mobius is started with the stream, watch and self metrics, on the device's instance" do
    mobius = opts_of(specs(mobius: [persistence_dir: "/tmp/x"]), Mobius)

    assert mobius[:mobius_instance] == :soot_device_test_device
    assert mobius[:persistence_dir] == "/tmp/x"
    assert mobius[:autosave_interval] == 900
    # Mobius holds back and re-stamps what it records before time sync
    assert mobius[:clock] == SootDeviceProtocol.Telemetry.Clock
    assert opts_of(specs(), Pipeline)[:pre_sync] == :keep

    assert opts_of(specs(mobius: [clock: SomeClock, autosave_interval: nil]), Mobius)
           |> Keyword.take([:clock, :autosave_interval]) == [clock: SomeClock]

    # without a clock, pre-sync windows cannot be re-dated and are dropped
    no_clock = specs(mobius: [clock: nil])
    refute Keyword.has_key?(opts_of(no_clock, Mobius), :clock)
    assert opts_of(no_clock, Pipeline)[:pre_sync] == :drop

    described = Enum.map(mobius[:metrics], &{&1.__struct__, Enum.join(&1.name, "."), &1.tags})

    assert {Telemetry.Metrics.LastValue, "soot.environment.temperature_c", []} in described
    # the report counter that tells a fresh last value from a stale one
    assert {Telemetry.Metrics.Counter, "soot.environment.temperature_c", []} in described
    assert {Telemetry.Metrics.Summary, "sensor.environment.humidity", []} in described
    assert {Telemetry.Metrics.Counter, "door.opened.count", [:door]} in described
    assert {Telemetry.Metrics.Counter, "soot.door.opened", []} in described
    assert {Telemetry.Metrics.Summary, "sensor.environment.temperature_c", []} in described
    assert {Telemetry.Metrics.Summary, "soot_device.vm.memory_kb", []} in described

    # the two humidity fields share one Mobius metric
    assert Enum.count(described, &(elem(&1, 1) == "sensor.environment.humidity")) == 1
  end

  test "metrics/2 appends host-supplied definitions; mobius start? false leaves Mobius out" do
    extra = Telemetry.Metrics.last_value("host.thing.value")
    assert extra in Runtime.metrics(TestDevice, metrics: [extra])

    refute Mobius in ids(specs(mobius: [start?: false]))
  end

  test "a sub-minute batch resolution widens Mobius's per-second tier to two upload intervals" do
    defmodule Fast do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "s"

      identity do
        operational_storage(:memory)
      end

      telemetry do
        stream :fast do
          report(:batch, every: {5, :minute}, resolution: {10, :second})
          metric(:x, :last_value)
        end
      end
    end

    %{start: {Mobius, :start_link, [args]}} = hd(Runtime.child_specs(Fast, []))
    assert args[:database].second_capacity == 600

    %{start: {Mobius, :start_link, [args]}} =
      hd(Runtime.child_specs(Fast, mobius: [seconds: 90, minutes: 30]))

    assert args[:database].second_capacity == 90
    assert args[:database].minute_capacity == 30

    %{start: {Mobius, :start_link, [args]}} = hd(Runtime.child_specs(TestDevice, []))
    assert args[:database].second_capacity == 120
  end

  test "the pipeline is given each stream's mode, bindings and static columns" do
    telemetry = opts_of(specs(), Pipeline)

    assert telemetry[:base_url] == "https://soot.example.com"
    assert telemetry[:mobius] == :soot_device_test_device
    assert telemetry[:name] == Runtime.name(TestDevice, :telemetry)
    assert is_function(telemetry[:on_contract_refresh], 0)

    assert [{"environment", environment}, {"door", door}] = telemetry[:streams]

    assert environment == %{
             mode: :batch,
             interval_ms: 300_000,
             resolution_s: 60,
             static: %{"device_id" => "ACME-WIDGET-0001-000001", "site" => "north"},
             metrics: [
               %{
                 field: "temperature_c",
                 metric: "soot.environment.temperature_c",
                 type: :last_value,
                 tags: %{},
                 max_age_s: nil
               },
               %{
                 field: "humidity",
                 metric: "sensor.environment.humidity",
                 type: {:summary, :average},
                 tags: %{},
                 max_age_s: nil
               },
               %{
                 field: "humidity_sd",
                 metric: "sensor.environment.humidity",
                 type: {:summary, :std_dev},
                 tags: %{},
                 max_age_s: nil
               },
               %{
                 field: "door_opens",
                 metric: "door.opened.count",
                 type: :counter,
                 tags: %{door: "front"},
                 max_age_s: nil
               }
             ]
           }

    assert door == %{
             mode: :immediate,
             static: %{"device_id" => "ACME-WIDGET-0001-000001"},
             timestamp_field: :at
           }
  end

  describe "mqtt" do
    @describetag :tmp_dir

    defmodule Broker do
      use SootDevice,
        contract_url: "https://soot.example.com/.well-known/soot/contract",
        enroll_url: "https://soot.example.com/enroll",
        serial: "BROKER-1"

      identity do
        operational_storage(:memory)
      end

      mqtt do
        host("mqtt.example.com")
        port(8884)
        client_id("fixed-id")
        keepalive(30)
      end

      shadow do
        report(:firmware_version, value: "1")
      end
    end

    defp broker_specs(extra \\ []),
      do: Runtime.child_specs(Broker, [enrollment_token: "T", trust_pems: ["CA"]] ++ extra)

    test "the mqtt block starts the client, with the identity block's trust chain" do
      specs = broker_specs()
      assert MQTT.Client in ids(specs) and Shadow.Sync in ids(specs)

      mqtt = opts_of(specs, MQTT.Client)
      assert mqtt[:name] == Runtime.name(Broker, :mqtt)
      refute Keyword.has_key?(mqtt, :transport)

      assert mqtt[:transport_opts]
             |> Keyword.take([:host, :port, :keepalive, :client_id])
             |> Enum.sort() ==
               [client_id: "fixed-id", host: "mqtt.example.com", keepalive: 30, port: 8884]

      assert mqtt[:transport_opts][:trust_pems] == ["CA"]
      # the protocol supervisor adds the storage the certificate is read from
      assert {_module, _handle} = mqtt[:transport_opts][:storage]
    end

    test "the :mqtt start option is merged over the block; false turns MQTT off" do
      mqtt =
        [mqtt: [stale_check_ms: 5, transport_opts: [host: "other.example.com"]]]
        |> broker_specs()
        |> opts_of(MQTT.Client)

      assert mqtt[:stale_check_ms] == 5
      assert mqtt[:transport_opts][:host] == "other.example.com"
      assert mqtt[:transport_opts][:port] == 8884

      capture_log(fn ->
        refute MQTT.Client in ids(broker_specs(mqtt: false))
      end)
    end

    test "the block's own trust PEM and tls? false reach the transport", %{tmp_dir: tmp_dir} do
      trust = Path.join(tmp_dir, "broker_ca.pem")
      File.write!(trust, "BROKER-CA")

      code = """
      defmodule SootDevice.RuntimeTest.Plain do
        use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "P-1"

        identity do
          operational_storage :memory
        end

        mqtt do
          host "10.0.0.2"
          port 1883
          tls? false
          trust_pem_path #{inspect(trust)}
        end
      end
      """

      [{module, _}] = Code.compile_string(code)

      mqtt =
        module
        |> Runtime.child_specs(enrollment_token: "T", trust_pems: ["BACKEND-CA"])
        |> opts_of(MQTT.Client)

      assert mqtt[:transport_opts][:host] == "10.0.0.2"
      assert mqtt[:transport_opts][:port] == 1883
      assert mqtt[:transport_opts][:tls] == false
      assert mqtt[:transport_opts][:trust_pems] == ["BROKER-CA"]
    end

    test "a host given only at start is enough" do
      specs = specs(mqtt: [transport_opts: [host: "late.example.com"]])
      assert opts_of(specs, MQTT.Client)[:transport_opts][:host] == "late.example.com"
      assert Shadow.Sync in ids(specs)
    end
  end

  test "contract refresh is wired to hand bundles to the pipeline" do
    contract = opts_of(specs(), Contract.Refresh)
    assert contract[:url] == "https://soot.example.com/.well-known/soot/contract"
    assert is_function(contract[:on_change], 1)
  end

  test "samplers: one per `sample`, reporting rows only for immediate streams, plus self-metrics" do
    specs = specs()

    environment = opts_of(specs, {Sampler, :environment})
    assert environment[:event] == [:soot, :environment]
    assert environment[:interval] == 1_000
    assert environment[:stream] == "environment"
    refute Keyword.has_key?(environment, :report_to)

    self = opts_of(specs, {Sampler, SelfMetrics})
    assert self[:event] == [:soot_device, :vm]
    assert self[:interval] == 10_000

    refute {Sampler, SelfMetrics} in ids(specs(mobius: [self_metrics?: false]))
  end

  test "health: a tame MobiusSmarts config over the self-metrics plus declared watches" do
    config = Runtime.health_config(TestDevice)

    assert config[:resolution] == {1, :minute}
    assert config[:false_alarm_every] == {1, :week}
    assert config[:novelty] == false
    assert config[:trend_resolution] == {1, :hour}
    assert config[:mobius_instance] == :soot_device_test_device

    assert [
             "soot_device.vm.memory_kb",
             "soot_device.vm.process_count",
             "soot_device.vm.run_queue",
             declared
           ] = config[:watch]

    assert Enum.sort(declared) ==
             [
               ceiling: 85.0,
               histogram: false,
               metric: "sensor.environment.temperature_c",
               tags: %{}
             ]

    assert %MobiusSmarts.Config{} = MobiusSmarts.Config.new!(config)

    smarts = opts_of(specs(), MobiusSmarts)
    assert smarts[:name] == Runtime.name(TestDevice, :health)

    refute MobiusSmarts in ids(specs(health: false))
    assert Runtime.health_config(TestDevice, health: false) == nil
  end

  test "use SootDevice without :contract_url or :serial raises" do
    assert_raise Spark.Options.ValidationError, ~r/contract_url/, fn ->
      defmodule BadDevice do
        use SootDevice, enroll_url: "https://x", serial: "x"
      end
    end

    assert_raise Spark.Options.ValidationError, ~r/serial/, fn ->
      defmodule BadDevice2 do
        use SootDevice, contract_url: "https://x", enroll_url: "https://y"
      end
    end
  end
end
