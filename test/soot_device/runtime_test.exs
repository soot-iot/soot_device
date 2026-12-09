defmodule SootDevice.RuntimeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDevice.{Runtime, Sampler, SelfMetrics, ShadowReporter}
  alias SootDevice.Test.TestDevice
  alias SootDeviceProtocol.{Actions, Commands, Contract, Enrollment, MQTT, Shadow, Topics}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Telemetry.Pipeline

  @mqtt [mqtt: [transport: TestTransport, transport_opts: []]]

  defp specs(extra \\ []),
    do: Runtime.child_specs(TestDevice, with_transport([enrollment_token: "TOKEN"] ++ extra))

  # :emqtt is not a dependency of this project, and a device that wants
  # MQTT does not start without a client. The test transport stands in.
  defp with_transport(opts) do
    case Keyword.get(opts, :mqtt) do
      false -> opts
      nil -> Keyword.put(opts, :mqtt, transport: TestTransport)
      given -> Keyword.put(opts, :mqtt, Keyword.put_new(given, :transport, TestTransport))
    end
  end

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
             Actions,
             Topics,
             Pipeline,
             ShadowReporter,
             {Sampler, :environment},
             {Sampler, SelfMetrics},
             MobiusSmarts
           ]
  end

  test "with MQTT switched off, shadow, commands and actions are left out with a warning" do
    log =
      capture_log(fn ->
        assert ids(specs(mqtt: false)) == [
                 Mobius,
                 Enrollment,
                 Contract.Refresh,
                 Pipeline,
                 {Sampler, :environment},
                 {Sampler, SelfMetrics},
                 MobiusSmarts
               ]
      end)

    assert log =~ "declares shadow but MQTT is switched off"
    assert log =~ "declares commands but MQTT is switched off"
  end

  test "MQTT needs no configuration: the broker and the topics come from the contract bundle" do
    specs = specs(@mqtt)

    mqtt = opts_of(specs, MQTT.Client)
    assert mqtt[:name] == Runtime.name(TestDevice, :mqtt)
    # no host, port, tls or client id: the transport takes the address
    # from the bundle and the identity from enrollment, both in storage
    assert Keyword.keys(mqtt[:transport_opts]) |> Enum.sort() == [
             :keepalive,
             :storage,
             :trust_pems
           ]

    shadow = opts_of(specs, Shadow.Sync)
    assert shadow[:handlers][:led]
    assert shadow[:mqtt_client] == Runtime.name(TestDevice, :mqtt)
    assert {_module, _handle} = shadow[:storage]
    # no topic, qos or retain: they are the bundle's
    assert Keyword.keys(shadow) |> Enum.sort() == [:handlers, :mqtt_client, :name, :storage]

    commands = opts_of(specs, Commands.Dispatcher)
    assert Map.keys(commands[:handlers]) |> Enum.sort() == ["read_config", "reboot"]
    assert Keyword.keys(commands) |> Enum.sort() == [:handlers, :mqtt_client, :name, :storage]

    actions = opts_of(specs, Actions)
    assert actions[:name] == Runtime.name(TestDevice, :actions)
    assert actions[:mqtt_client] == Runtime.name(TestDevice, :mqtt)

    reporter = opts_of(specs, ShadowReporter)
    assert reporter[:shadow] == Runtime.name(TestDevice, :shadow)

    assert [%{key: :firmware_version, value: "0.4.2", every: nil}, %{key: :uptime, every: 60_000}] =
             reporter[:reports]
  end

  describe "without the :emqtt client" do
    setup do
      # :emqtt is not a dependency of this project
      refute Code.ensure_loaded?(:emqtt)
      :ok
    end

    test "a device that declares shadow or commands does not start, and says what to add" do
      error =
        assert_raise ArgumentError, fn ->
          Runtime.child_specs(TestDevice, enrollment_token: "TOKEN")
        end

      assert error.message =~ "SootDevice.Test.TestDevice needs MQTT (it declares a shadow)"
      assert error.message =~ "the :emqtt client is not available"
      assert error.message =~ ~s({:emqtt, "~> 1.16"})
      assert error.message =~ "mqtt: false"

      # the same when it is started, also under the application's supervisor
      assert_raise ArgumentError, ~r/\{:emqtt, "~> 1.16"\}/, fn ->
        TestDevice.start_link(enrollment_token: "TOKEN", name: :no_emqtt_device)
      end

      Process.flag(:trap_exit, true)

      assert {:error,
              {:shutdown,
               {:failed_to_start_child, TestDevice,
                {:EXIT, {%ArgumentError{message: message}, _stack}}}}} =
               Supervisor.start_link([{TestDevice, enrollment_token: "TOKEN"}],
                 strategy: :one_for_one
               )

      assert message =~ ~s({:emqtt, "~> 1.16"})
    end

    test "a device that only declares topic handlers does not start either" do
      code = """
      defmodule SootDevice.RuntimeTest.TopicsOnly do
        use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "T-2"

        identity do
          operational_storage :memory
        end

        topics do
          on_message :notices, fn _payload, _meta -> :ok end
        end
      end
      """

      [{module, _}] = Code.compile_string(code)
      opts = [enrollment_token: "T", trust_pems: ["CA"]]

      assert_raise ArgumentError,
                   ~r/declares topic handlers.*:emqtt client is not available/s,
                   fn ->
                     Runtime.child_specs(module, opts)
                   end

      # a transport of the caller's own will do
      specs = Runtime.child_specs(module, opts ++ @mqtt)
      topics = opts_of(specs, Topics)
      assert Map.keys(topics[:handlers]) == ["notices"]
      assert topics[:name] == Runtime.name(module, :topics)
      assert topics[:mqtt_client] == Runtime.name(module, :mqtt)

      # and so will running without MQTT on purpose
      log =
        capture_log(fn ->
          specs = Runtime.child_specs(module, opts ++ [mqtt: false])
          refute MQTT.Client in ids(specs)
          refute Topics in ids(specs)
        end)

      assert log =~ "declares topic handlers but MQTT is switched off"
    end
  end

  test "a device that asks for nothing over MQTT runs without it when :emqtt is missing" do
    code = """
    defmodule SootDevice.RuntimeTest.TelemetryOnly do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "T-1"

      identity do
        operational_storage :memory
      end
    end
    """

    [{module, _}] = Code.compile_string(code)

    log =
      capture_log(fn ->
        specs = Runtime.child_specs(module, enrollment_token: "T", trust_pems: ["CA"])
        refute MQTT.Client in ids(specs)
        refute Actions in ids(specs)

        # with a transport there is one, and actions with it
        specs = Runtime.child_specs(module, [enrollment_token: "T", trust_pems: ["CA"]] ++ @mqtt)
        assert MQTT.Client in ids(specs)
        assert Actions in ids(specs)
      end)

    refute log =~ "emqtt"
  end

  test "the shadow block's resource picks the bundle's shadow declaration" do
    code = """
    defmodule SootDevice.RuntimeTest.Valve do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "V-1"

      identity do
        operational_storage :memory
      end

      shadow do
        resource "Acme.ValveShadow"
        on_change :open, fn _value, _meta -> :ok end
      end
    end
    """

    [{module, _}] = Code.compile_string(code)

    shadow =
      module
      |> Runtime.child_specs([enrollment_token: "T", trust_pems: ["CA"]] ++ @mqtt)
      |> opts_of(Shadow.Sync)

    assert shadow[:resource] == "Acme.ValveShadow"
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

    %{start: {Mobius, :start_link, [args]}} = hd(specs())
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
        keepalive(30)
      end

      shadow do
        report(:firmware_version, value: "1")
      end
    end

    defp broker_specs(extra \\ []),
      do:
        Runtime.child_specs(
          Broker,
          with_transport([enrollment_token: "T", trust_pems: ["CA"]] ++ extra)
        )

    test "the mqtt block overrides the bundle's broker; trust is the identity block's" do
      {specs, _log} = with_log(fn -> broker_specs() end)
      assert MQTT.Client in ids(specs) and Shadow.Sync in ids(specs)

      mqtt = opts_of(specs, MQTT.Client)
      assert mqtt[:name] == Runtime.name(Broker, :mqtt)

      assert mqtt[:transport_opts]
             |> Keyword.drop([:trust_pems, :storage])
             |> Enum.sort() == [host: "mqtt.example.com", keepalive: 30, port: 8884]

      assert mqtt[:transport_opts][:trust_pems] == ["CA"]
      # the protocol supervisor adds the storage the certificate is read from
      assert {_module, _handle} = mqtt[:transport_opts][:storage]
    end

    test "the :mqtt start option is merged over the block; false turns MQTT off" do
      {specs, _log} =
        with_log(fn ->
          broker_specs(mqtt: [stale_check_ms: 5, transport_opts: [host: "other.example.com"]])
        end)

      mqtt = opts_of(specs, MQTT.Client)

      assert mqtt[:stale_check_ms] == 5
      assert mqtt[:transport_opts][:host] == "other.example.com"
      assert mqtt[:transport_opts][:port] == 8884

      capture_log(fn ->
        refute MQTT.Client in ids(broker_specs(mqtt: false))
      end)
    end

    test "the block's own trust PEM and tls false reach the transport", %{tmp_dir: tmp_dir} do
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
          tls false
          trust_pem_path #{inspect(trust)}
        end
      end
      """

      [{module, _}] = Code.compile_string(code)

      {specs, _log} =
        with_log(fn ->
          Runtime.child_specs(
            module,
            with_transport(enrollment_token: "T", trust_pems: ["BACKEND-CA"])
          )
        end)

      mqtt = opts_of(specs, MQTT.Client)

      assert mqtt[:transport_opts][:host] == "10.0.0.2"
      assert mqtt[:transport_opts][:port] == 1883
      assert mqtt[:transport_opts][:tls] == false
      assert mqtt[:transport_opts][:trust_pems] == ["BROKER-CA"]
    end

    test "a host given only at start overrides the bundle's as well" do
      {specs, _log} =
        with_log(fn -> specs(mqtt: [transport_opts: [host: "late.example.com"]]) end)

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

    # MobiusSmarts reads through the source that applies the tolerances:
    # those of the self-metrics, and the declared watch's own.
    assert config[:source] == SootDevice.Health.Source

    assert Runtime.health_tolerances(TestDevice) == %{
             {"soot_device.vm.memory_kb", %{}} => {:relative, 0.1},
             {"soot_device.vm.process_count", %{}} => {:relative, 0.05},
             {"soot_device.vm.run_queue", %{}} => {:absolute, 0.25},
             {"sensor.environment.temperature_c", %{}} => {:absolute, 0.5}
           }

    smarts = opts_of(specs(), MobiusSmarts)
    assert smarts[:name] == Runtime.name(TestDevice, :health)
    assert smarts[:config] == config
    assert smarts[:tolerances] == Runtime.health_tolerances(TestDevice)

    refute MobiusSmarts in ids(specs(health: false))
    assert Runtime.health_config(TestDevice, health: false) == nil
  end

  test "health: a watch of a self-metric replaces the default entry and its tolerance" do
    defmodule OwnMemoryWatch do
      use SootDevice,
        contract_url: "https://soot.example.com/.well-known/soot/contract",
        enroll_url: "https://soot.example.com/enroll",
        serial: "OWN-MEMORY-WATCH"

      health do
        watch "soot_device.vm.memory_kb", tolerance: {:relative, 0.3}
        watch "soot_device.vm.run_queue"
      end
    end

    assert [
             "soot_device.vm.process_count",
             [metric: "soot_device.vm.memory_kb", tags: %{}, histogram: false],
             [metric: "soot_device.vm.run_queue", tags: %{}, histogram: false]
           ] = Runtime.health_config(OwnMemoryWatch)[:watch]

    assert Runtime.health_tolerances(OwnMemoryWatch) == %{
             {"soot_device.vm.memory_kb", %{}} => {:relative, 0.3},
             {"soot_device.vm.process_count", %{}} => {:relative, 0.05}
           }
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
