defmodule SootDevice.Test.TestDevice do
  @moduledoc false
  use SootDevice,
    contract_url: "https://soot.example.com/.well-known/soot/contract",
    enroll_url: "https://soot.example.com/enroll",
    serial: "ACME-WIDGET-0001-000001"

  identity do
    operational_storage(:memory)
  end

  shadow do
    on_change(:led, &__MODULE__.handle_led/2)
    on_change(:sample_rate, &__MODULE__.handle_sample_rate/2)
    report(:firmware_version, value: "0.4.2")
    report(:uptime, every: {1, :minute}, value: &__MODULE__.read_uptime/0)
  end

  commands do
    handle(:reboot, &__MODULE__.handle_reboot/2, payload_format: :empty)
    handle(:read_config, &__MODULE__.handle_read_config/2, payload_format: :json)
  end

  telemetry do
    stream :environment do
      report(:batch, every: {5, :minute}, resolution: {1, :minute})
      metric(:temperature_c, :last_value)
      metric(:humidity, :summary, "sensor.environment.humidity", stat: :average)
      metric(:humidity_sd, :summary, "sensor.environment.humidity", stat: :std_dev)
      metric(:door_opens, :counter, "door.opened.count", tags: [door: "front"])
      constant(:site, "north")
      sample(interval: {1, :second}, source: &__MODULE__.read_environment/0)
    end

    stream :door do
      report(:immediate)
      metric(:opened, :counter)
      timestamp_field(:at)
    end
  end

  mobius do
    instance(:soot_device_test_device)
  end

  health do
    watch("sensor.environment.temperature_c", ceiling: 85.0)
    trend_resolution({1, :hour})
  end

  def handle_led(_value, _meta), do: :ok
  def handle_sample_rate(_value, _meta), do: :ok
  def handle_reboot(_payload, _meta), do: :ok
  def handle_read_config(_payload, _meta), do: {:reply, "{}"}
  def read_environment, do: %{temperature_c: 21.5, humidity: 40}
  def read_uptime, do: 42
end
