defmodule SootDevice.InfoTest do
  use ExUnit.Case, async: true

  alias SootDevice.Dsl
  alias SootDevice.Info
  alias SootDevice.Test.TestDevice

  test "shadow_handlers/1 returns every on_change as a key/handler map" do
    handlers = Info.shadow_handlers(TestDevice)
    assert Map.keys(handlers) |> Enum.sort() == [:led, :sample_rate]
  end

  test "shadow_reports/1 returns every report declaration, in order" do
    assert [
             %Dsl.Shadow.Report{key: :firmware_version, value: "0.4.2", every: nil},
             %Dsl.Shadow.Report{key: :uptime, every: {1, :minute}, value: value}
           ] = Info.shadow_reports(TestDevice)

    assert is_function(value, 0)
  end

  test "shadow_options/1: the shadow resource, when the device names one" do
    assert Info.shadow_options(TestDevice) == [resource: nil]
  end

  test "commands/1 returns every command handler entity" do
    commands = Info.commands(TestDevice)
    assert Enum.map(commands, & &1.name) == [:reboot, :read_config]
    assert is_function(hd(commands).handler, 2)
  end

  test "streams/1 returns every stream with its report mode, metrics, constants and sampler" do
    assert [environment, door] = Info.streams(TestDevice)

    assert %Dsl.Telemetry.Stream{
             name: :environment,
             report: %Dsl.Telemetry.Report{
               mode: :batch,
               every: {5, :minute},
               resolution: {1, :minute}
             },
             sample: %Dsl.Telemetry.Sample{interval: {1, :second}},
             constants: [%Dsl.Telemetry.Constant{field: :site, value: "north"}]
           } = environment

    assert [
             %Dsl.Telemetry.Metric{
               field: :temperature_c,
               type: :last_value,
               name: nil,
               stat: :average
             },
             %Dsl.Telemetry.Metric{
               field: :humidity,
               type: :summary,
               name: "sensor.environment.humidity"
             },
             %Dsl.Telemetry.Metric{field: :humidity_sd, stat: :std_dev},
             %Dsl.Telemetry.Metric{field: :door_opens, type: :counter, tags: [door: "front"]}
           ] = environment.metrics

    assert %Dsl.Telemetry.Stream{
             name: :door,
             report: %Dsl.Telemetry.Report{mode: :immediate, every: nil},
             sample: nil,
             timestamp_field: :at
           } = door
  end

  test "identity/1 returns a flat keyword list with defaults" do
    identity = Info.identity(TestDevice)
    assert identity[:operational_storage] == :memory
    assert identity[:storage_dir] == "/data/soot"
    assert identity[:enrollment_token_env] == "SOOT_ENROLLMENT_TOKEN"
  end

  test "telemetry_options/1 applies defaults" do
    assert Info.telemetry_options(TestDevice) == [
             base_url: nil,
             outbox_rows: 1_000,
             outbox_bytes: 1_048_576,
             max_batch_rows: 1_000
           ]
  end

  test "mobius_options/1 merges the block over Nerves-friendly defaults" do
    options = Info.mobius_options(TestDevice)

    assert options[:instance] == :soot_device_test_device
    assert options[:start?] == true
    assert options[:persistence_dir] == "/data"
    assert options[:autosave_interval] == 900
    assert options[:self_metrics?] == true
    assert options[:self_metrics_interval] == {10, :second}
    assert options[:seconds] == nil
  end

  test "mobius_options/1 keeps an explicit nil autosave_interval" do
    defmodule NoAutosave do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "s"

      mobius do
        autosave_interval(nil)
      end
    end

    assert Info.mobius_options(NoAutosave)[:autosave_interval] == nil
  end

  test "health_options/1 and health_watches/1" do
    options = Info.health_options(TestDevice)

    assert options[:enabled?] == true
    assert options[:resolution] == {1, :minute}
    assert options[:false_alarm_every] == {1, :week}
    assert options[:trend_resolution] == {1, :hour}
    assert options[:novelty] == false

    assert [%Dsl.Health.Watch{metric: "sensor.environment.temperature_c", ceiling: 85.0}] =
             Info.health_watches(TestDevice)
  end

  test "a device with no optional sections gets the defaults" do
    defmodule Bare do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "s"
    end

    assert Info.streams(Bare) == []
    assert Info.mobius_options(Bare)[:instance] == :mobius
    assert Info.mobius_options(Bare)[:autosave_interval] == 900
    assert Info.health_options(Bare)[:enabled?] == true
    assert Info.health_watches(Bare) == []
  end
end
