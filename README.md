# soot_device

Declarative device definition for the [Soot](https://github.com/soot-iot/soot)
framework, on top of
[`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol).
Built for Nerves: pure Elixir, no NIFs.

One module describes the device. It compiles into a supervision tree that
enrolls the device, keeps its contract bundle fresh, runs MQTT shadow and
commands, stores numeric data in [Mobius](https://github.com/mobius-home/mobius),
uploads telemetry as Arrow, and watches its own health with
[MobiusSmarts](https://github.com/lawik/mobius_smarts).

```elixir
defmodule MyDevice do
  use SootDevice,
    contract_url: "https://soot.example.com/.well-known/soot/contract",
    enroll_url: "https://soot.example.com/enroll",
    serial: "ACME-EU-WIDGET-0001-000001"

  identity do
    bootstrap_cert_path "/etc/soot/bootstrap.pem"
    bootstrap_key_path "/etc/soot/bootstrap.key"
    trust_pem_path "/etc/soot/trust.pem"
    storage_dir "/data/soot"
  end

  shadow do
    on_change :led, &MyDevice.handle_led/2
    report :firmware_version, value: "1.4.0"
    report :uptime_s, value: &MyDevice.uptime/0, every: {1, :minute}
  end

  commands do
    handle :reboot, &MyDevice.handle_reboot/2, payload_format: :empty
  end

  telemetry do
    # Batched: one row per minute, uploaded every five.
    stream :environment do
      report :batch, every: {5, :minute}, resolution: {1, :minute}
      metric :temperature_c, :last_value
      metric :humidity, :summary
      metric :door_opens, :counter, "door.opened.count"
      sample interval: {1, :second}, source: &MyDevice.read_environment/0
    end

    # Immediate: each row goes out when it is reported.
    stream :door do
      report :immediate
    end
  end

  def read_environment, do: %{temperature_c: 21.4, humidity: 40.2}
  def uptime, do: System.monotonic_time(:second)
  def handle_led(_value, _meta), do: :ok
  def handle_reboot(_payload, _meta), do: :ok
end
```

In the host application:

```elixir
Supervisor.start_link([{MyDevice, mqtt: mqtt_opts}], strategy: :one_for_one)
```

and where the door switch is handled:

```elixir
:telemetry.execute([:door, :opened], %{count: 1})
MyDevice.report(:door, %{open: true})
```

## Installation

Not on Hex yet:

```elixir
{:soot_device, github: "soot-iot/soot_device", branch: "main"}
```

This brings in `soot_device_protocol`, Mobius, `arrow` and MobiusSmarts (with
`nx` on its pure-Elixir binary backend) from GitHub.

## Telemetry: batched or immediate

It is the device module that decides how each stream reaches the backend.

Numeric data is stored in Mobius. Values get there as `:telemetry` events,
from a stream's `sample`, from `MyDevice.measure/2` / `report/2`, or from the
application's own `:telemetry.execute/3` calls. Each `metric field, type`
registers a Mobius metric and binds it to a field of the stream's schema.
Without a name the metric is `"soot.<stream>.<field>"`, which is what the
stream's sampler emits; give a `Telemetry.Metrics` name as the third argument
to bind a field to an event the application emits itself.

| metric type | value of the field in each row |
| --- | --- |
| `:last_value` | the value at the end of the window |
| `:counter`, `:sum` | the increase over the window (`:sum` takes integers) |
| `:summary` | average of the observations in the window; `stat: :std_dev` or `:reports` for the others |

* `report :batch, every:, resolution:` uploads one row per `resolution`
  window of Mobius history every `every` (defaults: 5 minutes, 1 minute).
  Nothing is buffered outside Mobius, and the upload position only advances
  when the backend accepts a batch.
* `report :immediate` uploads each row given to `MyDevice.report(stream, row)`
  (or returned by the stream's `sample`) at once. A failed upload waits in a
  bounded in-memory outbox and is retried; that outbox does not survive a
  restart.

The stream's schema and fingerprint come from the backend's contract bundle;
a stream uploads nothing until the bundle has arrived, and asks for a fresh
one when the backend reports a fingerprint mismatch. The schema's `device_id`
field, if it has one, is filled with the serial; `constant field, value` sets
any other fixed column; the `monotonic` field gets the row's sequence number.

### What survives an outage

A batch stream's backlog is what Mobius still holds. With Mobius's default
tiers: per-minute data for 2 hours, hourly for 2 days, daily for 60 days. A
one-minute stream therefore catches up completely after an outage of up to
2 hours; beyond that the gap is filled with one row per hour, then one per
day. Counter/sum increases and summary statistics in those rows are exact
for the stretch they cover; `:last_value` fields hold the value at each
retained snapshot. A sub-minute resolution relies on Mobius's per-second
tier, which the device sizes to two upload intervals (at most an hour), so
such a stream only catches up at full resolution over that span.

Mobius saves its history to `persistence_dir` (default `/data`) every
`autosave_interval` seconds (default 300) and on clean shutdown; a power cut
loses what was recorded since the last save.

## Mobius and self-metrics

```elixir
mobius do
  persistence_dir "/data"       # default
  autosave_interval 300         # seconds; nil to save on shutdown only
  clock NervesTime              # hold snapshots until the clock is set
  self_metrics? true            # default
  metrics &MyDevice.extra_metrics/0
  # start? false                # the host runs its own instance
end
```

Set `clock` on devices that boot without the correct time: otherwise
whatever is recorded before the clock is set is stored, and uploaded, with
the boot-time timestamps.

The device records a small set of BEAM measurements about itself every 10
seconds, in the same Mobius instance, as summary metrics
`soot_device.vm.{memory_kb, process_count, run_queue, atom_count, port_count}`
(`SootDevice.SelfMetrics`). When the host runs Mobius itself, give it
`SootDevice.Runtime.metrics(MyDevice)`.

## Health

MobiusSmarts is started with a deliberately tame configuration: it watches
`memory_kb`, `process_count` and `run_queue` at one-minute resolution with a
budget of one false alarm a week, with no limits, trend projections or
cross-metric novelty.

```elixir
health do
  watch "sensor.environment.temperature_c", ceiling: 85.0
  trend_resolution {1, :hour}     # required once a watch has a ceiling/floor
  # false_alarm_every {2, :week}
  # enabled? false
end
```

`MyDevice.health()` returns `{:ok, status}` with MobiusSmarts' status map
(`:level` is `:ok`, `:watch`, `:degraded` or `:critical`; `:findings` lists
active conditions) or `{:error, :not_running}`. Findings are also emitted as
`[:mobius_smarts, :finding, ...]` telemetry events. Delivering alerts is left
to the application.

## MQTT, shadow and commands

There is no `mqtt` block: pass `mqtt: [transport: ..., transport_opts: ...]`
when starting the device (see `SootDeviceProtocol.MQTT.Client`). Without it,
the `shadow` and `commands` blocks are not started and a warning is logged.

## Installer

```bash
mix igniter.install soot_device
```

generates:

* `lib/<app>/device.ex` — the device module. With `--example` (default) it
  declares `:cpu`, `:memory` and `:disk` batch streams, matching the
  backend's default streams, fed by a generated
  `<App>.Telemetry.SystemHealth` sampler module.
* `lib/<app>/soot_device_config.ex` — reads URLs, serial and storage settings
  from the application environment and starts the device only on a target
  (not on the host, unless told to).
* tests (`--tests`, default): a host-side suite and a QEMU integration suite
  with its helper, via `mix soot_device.gen.tests`.

`--bootstrap-cert` / `--bootstrap-key` copy bootstrap credentials into
`rootfs_overlay/etc/soot/`.

For imperative control instead of the DSL, use
`mix igniter.install soot_device_protocol`.

## Development

`mix test` runs the unit suite and an end-to-end test of a DSL device against
an in-process backend. Two tagged suites are excluded by default:
`--include install_e2e` generates a project with the installer and runs its
tests; `--include qemu` needs `qemu-system-aarch64` and a built firmware.
