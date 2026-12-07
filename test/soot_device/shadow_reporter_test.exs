defmodule SootDevice.ShadowReporterTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDevice.ShadowReporter
  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.Client
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Shadow
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Test.PKI

  setup do
    ca = PKI.build_ca()
    storage = Storage.Memory.open!()
    PKI.enroll(storage, ca, PKI.uuid(), PKI.uuid())

    fixture = PKI.build_bundle(ca, shadow: [reported_attributes: ["uptime_s"]])
    bundle = Bundle.from_manifest(fixture.manifest, fixture.assets)

    mqtt = start_supervised!({Client, transport: TestTransport, transport_opts: [], name: nil})

    shadow =
      start_supervised!(
        {Shadow.Sync, mqtt_client: mqtt, storage: storage, bundle: bundle, name: nil}
      )

    %{shadow: shadow}
  end

  test "reports once at start and again on its interval", %{shadow: shadow} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    tick = fn -> Agent.get_and_update(counter, &{&1 + 1, &1 + 1}) end

    start_supervised!(
      {ShadowReporter, shadow: shadow, reports: [%{key: :uptime_s, value: tick, every: 10}]}
    )

    wait_until(fn -> Shadow.Sync.current(shadow)["uptime_s"] >= 3 end)
  end

  test "a key the backend's shadow does not declare is refused, and that is logged once",
       %{shadow: shadow} do
    log =
      capture_log(fn ->
        start_supervised!(
          {ShadowReporter,
           shadow: shadow,
           reports: [
             %{key: :serial, value: "X-1", every: 5},
             %{key: :uptime_s, value: 1, every: nil}
           ]}
        )

        wait_until(fn -> Shadow.Sync.current(shadow) == %{"uptime_s" => 1} end)
        Process.sleep(50)
      end)

    assert [_, _] = String.split(log, "shadow report :serial refused")
    assert Shadow.Sync.current(shadow) == %{"uptime_s" => 1}
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
