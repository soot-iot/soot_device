# soot_device

Declarative device definition for the [Soot](https://github.com/soot-iot/soot)
framework, on top of
[`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol).
Built for Nerves: pure Elixir, no NIFs.

One module describes the device. It compiles into a supervision tree that
enrolls the device, keeps its contract bundle fresh, runs the MQTT shadow,
commands and actions the backend declares, stores numeric data in
[Mobius](https://github.com/mobius-home/mobius), uploads telemetry as Arrow, and
watches its own health with [MobiusSmarts](https://github.com/lawik/mobius_smarts).

The device module says what the device does, not how the backend is laid out.
Who the device is (its device id and tenant id) comes from enrollment; where the
MQTT broker is, and every topic, QoS and payload format, come from the contract
bundle the backend publishes.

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
    handle :reboot, &MyDevice.handle_reboot/2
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
Supervisor.start_link([MyDevice], strategy: :one_for_one)
```

and where the door switch is handled:

```elixir
:telemetry.execute([:door, :opened], %{count: 1})
MyDevice.report(:door, %{open: true})
```

and to call an action the backend serves:

```elixir
{:ok, config} = MyDevice.call_action(:claim_config, %{slot: 1})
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
| `:last_value` | the latest value, while it is fresh (see "Stale values") |
| `:counter`, `:sum` | the increase over the window (`:sum` takes integers) |
| `:summary` | average of the observations in the window; `stat: :std_dev` or `:reports` for the others |

* `report :batch, every:, resolution:` uploads one row per `resolution`
  window of Mobius history every `every` (defaults: 5 minutes, 1 minute).
  Nothing is buffered outside Mobius, and the upload position only advances
  when the backend accepts a batch. A batch that could not be delivered is
  retried unchanged (same rows, same sequence numbers) before anything newer
  is sent, so the backend can tell a retry from new data.
* `report :immediate` uploads each row given to `MyDevice.report(stream, row)`
  (or returned by the stream's `sample`) at once. A failed upload waits in a
  bounded in-memory outbox and is retried; that outbox does not survive a
  restart.

The stream's schema and fingerprint come from the backend's contract bundle;
a stream uploads nothing until the bundle has arrived, and asks for a fresh
one when the backend reports a fingerprint mismatch. `constant field, value`
sets a fixed column; the `monotonic` field gets the row's sequence number.
Fields the schema marks `server_set` (the backend's default streams do that
for `device_id` and `tenant_id`, which it takes from the client certificate)
are never sent; a `device_id` field that is not server-set gets the serial.

### Stale values

Mobius keeps a last value until it is replaced. So that a sensor which has
stopped reporting does not go on producing rows with its final reading, a
`:last_value` field only gets a value while the metric is being reported:

```elixir
metric :temperature_c, :last_value                        # reported in this window, or null
metric :battery_v, :last_value, max_age: {10, :minute}    # a slow sensor: valid for 10 minutes
metric :setpoint_c, :last_value, max_age: :infinity       # state that holds until changed
```

`max_age` is how long a reported value stays valid, counted back from the end
of each window; the default is the stream's `resolution`. When no report is
that recent, the field is null in that row. If the schema says the field is
`required`, the row is not sent at all, and if nothing in a window has a
value there is no row. Counters, sums and summaries need no such rule: with no
events they are 0 or absent by themselves.

### Before the clock is set

A Nerves device usually boots without the right time. Until the clock is
synchronised (NervesTime is asked when it is running; it is not a dependency)
nothing is uploaded. What was recorded in the meantime is not lost and not
misdated:

* Mobius holds back the snapshots it takes before the clock is set (its last
  100, so about the last 100 seconds before sync) and re-stamps them with the
  real time afterwards. They are then uploaded like any other window.
  Anything recorded earlier than that before the sync is not kept.
* An immediate row reported before the sync is kept in the outbox and
  uploaded with the time it was really reported at.

`mobius do clock ... end` names the module that answers "is the clock set?";
the default, `SootDeviceProtocol.Telemetry.Clock`, uses NervesTime when
present and otherwise accepts any time later than the firmware build. With
`clock nil` Mobius cannot re-stamp, and windows recorded before the sync are
dropped rather than uploaded with a wrong time.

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

### Flash wear

* Mobius rewrites its history file in `persistence_dir` (default `/data`) on
  clean shutdown and every `autosave_interval` seconds. The default is 900
  (96 writes a day). A power cut loses what was recorded since the last save;
  what matters of that is the part not yet uploaded, normally one upload
  interval per batch stream and more only during an outage. Shorten the
  interval if an outage backlog must survive power loss, lengthen it or set
  `nil` (save on shutdown only) to write less.
* A batch stream writes its position twice per uploaded batch.
* An immediate stream does not write per row; sequence numbers are reserved
  100 at a time, so a crash leaves a gap in the numbering, never a repeat.

## Mobius and self-metrics

```elixir
mobius do
  persistence_dir "/data"       # default
  autosave_interval 900         # default, seconds; nil to save on shutdown only
  # clock MyApp.GnssClock       # default: NervesTime if present
  self_metrics? true            # default
  metrics &MyDevice.extra_metrics/0
  # start? false                # the host runs its own instance
end
```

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
  watch "sensor.environment.temperature_c", ceiling: 85.0, tolerance: {:absolute, 0.5}
  trend_resolution {1, :hour}     # required once a watch has a ceiling/floor
  # false_alarm_every {2, :week}
  # enabled? false
end
```

`MyDevice.health()` returns `{:ok, status}` with MobiusSmarts' status map
(`:level` is `:ok`, `:watch`, `:degraded` or `:critical`; `:findings` lists
active conditions; `:metrics` says for each watched metric whether detection
is running) or `{:error, :not_running}`. Findings are also emitted as
`[:mobius_smarts, :finding, ...]` telemetry events. Delivering alerts is left
to the application.

### What to expect, and when

A metric is watched once MobiusSmarts has a baseline for it, and a baseline
needs 60 consecutive one-minute windows in which the level did not change. So
for the first hour after boot every metric reads `detection: :learning`:

```elixir
%{metric: "soot_device.vm.process_count", detection: :learning,
  learning: %{reason: :insufficient, windows: 43, needed: 60, seen: 43, stalls: 0, eta_s: 1020},
  explanation: "Learning: 43 of 60 windows collected; detection starts in about 17 min if the metric holds steady."}
```

`windows` is the count that has to reach `needed`. `seen` is every window in
view and may pass `needed` without anything happening. If the level changes
while learning, `windows` starts again, `reason` becomes `:unsettled` and
`stalls` goes up by one; `eta_s` is then the earliest possible time, not a
forecast. `SootDevice.Health` describes every field.

On an idle Raspberry Pi 3 A+ (the recording the tests replay,
`test/fixtures/health/rpi3a_idle.csv`) the process count and the run queue
were watched 60 minutes after boot. BEAM memory climbed from 31 to 52 MB in
the first 50 minutes and fell back twice before it stayed near 50 MB, and
was watched some 85 to 130 minutes after boot (it depends on the minute the
device boots in). From then on the healthy reading is `level: :ok`,
`findings: []` and `detection: :active` for every metric.

Baselines are held in memory. After a restart MobiusSmarts fits them again
from the history Mobius saved, which is immediate when the device was away
for less than three minutes and the metric looks as it did before, and costs
the learning period again otherwise (a power cut loses the history since the
last autosave, 15 minutes apart by default, which is a gap of its own; BEAM
memory needs its time after every boot).

### Tolerance

MobiusSmarts sizes every threshold from the metric's own window-to-window
noise. A polled gauge on an idle device has next to none (the process count
of the Pi sat at 299 or 300, so one more process was a change of level), or
moves in steps (BEAM memory, as processes grow and are collected). Left
alone, such a metric either never gets a baseline or reports trifles. A
`tolerance` says how large a change is worth knowing about: `{:relative,
0.1}` is 10 % of the value, `{:absolute, 0.5}` is in the metric's unit. The
self-metrics have one each (`SootDevice.SelfMetrics.tolerances/0`):

| metric          | tolerance      |
| --------------- | -------------- |
| `memory_kb`     | 10 %           |
| `process_count` | 5 %            |
| `run_queue`     | 0.25           |

On a metric that is otherwise still, a sustained change of the size of the
tolerance is reported after about twenty minutes, twice the tolerance within
about seven, more than 3.5 times within three, and half of it or less never.
Injected into the Pi recording: 15 % more memory, a leak of half a megabyte a
minute, fifty more processes, two more processes a minute or a run queue of
0.5 were all reported; ten more processes for ten minutes (an SSH session)
or one runnable process seen once a minute for twenty minutes were not. To choose differently, declare the watch
yourself: `watch "soot_device.vm.memory_kb", tolerance: {:relative, 0.2}`
replaces the default entry. A `watch` without a tolerance is passed to
MobiusSmarts as it is, which suits a metric with real noise of its own (a
duration, a sensor reading).

MobiusSmarts has no such setting itself, so soot_device applies the tolerance
in the data source MobiusSmarts reads through: every window average the
detectors see is moved up or down by the tolerance in a fixed, balanced
pattern, which makes the tolerance the metric's noise
(`SootDevice.Health.Source`; the stored and uploaded data are untouched, and
the values quoted in a finding are off by up to the tolerance). It is a
workaround and is marked as one.

## MQTT: shadow, commands, actions and topics

Nothing about MQTT has to be declared. The device connects

* to the broker named in the contract bundle (`broker.json`),
* with MQTT 5 and the operational certificate it received at enrollment (the
  key is handed to `:ssl` in memory, never written out),
* as itself: client id = its device id, username = its tenant id, the two
  UUIDs the backend assigned at enrollment. The broker checks that pair against
  the certificate, and the backend's ACLs are written in terms of them, so they
  are not options.

It verifies the broker's chain and host name and keeps the connection up: it
reconnects with backoff, subscribes again, publishes the shadow's reported
state and asks for the desired state again, and reconnects when the enrolled
certificate is replaced or a new bundle names another broker. It starts even
if the device is not enrolled or no bundle has arrived yet.

On the device, `MyDevice.mqtt_connected?()` says whether it is connected, and
`MyDevice.shadow()` returns the reported state as the device holds it
(`{:ok, %{"firmware_version" => "0.1.0", "uptime_s" => 420, "identify" =>
true}}`). Each connect is logged (`soot_device_protocol mqtt: connected to
<host>:<port>`).

```elixir
mqtt do
  # all optional: overrides of what the contract bundle says
  host "mqtt.soot.example.com"
  port 8884
  # tls false                               # a broker on a trusted local link
  # trust_pem_path "/etc/soot/mqtt_ca.pem"  # default: the identity block's
end
```

For a value only known at runtime, pass `mqtt: [transport_opts: [host: ...]]`
when starting the device; it is merged over the block. `mqtt: false` leaves
MQTT out.

The MQTT client is `emqtt`. It comes with `soot_device_protocol`, built
without its QUIC transport, so there is no NIF to cross-compile and nothing to
add to the device project. Every device starts the client; it keeps trying
while the broker is unreachable, and enrollment, the contract and telemetry
uploads do not wait for it. `mqtt: false` leaves MQTT out: `shadow`,
`commands`, actions and `topics` then do not run, and a warning says so for
each the device declares.

### Topics come from the backend

There are no default topics and no topic options. The contract bundle lists
the backend's commands, actions, shadow and plain topics with their patterns
(`tenants/:tenant_id/devices/:device_id/...`); the device fills in its own ids
and uses the declared QoS, retain flags and payload formats.

* `commands do handle :reboot, &fun/2 end` — matched by name to a command in
  the bundle. The handler gets the payload decoded in the command's format and
  returns `:ok`, `{:reply, term}` or `{:error, reason}`; for a command the
  backend declares with `reply: true`, the answer (errors included) goes to
  the request's MQTT 5 response topic in the declared reply format. A handler
  without a command in the bundle is not subscribed anywhere, and a bundle
  command without a handler goes unanswered; both are logged as warnings.
* `shadow do ... end` — subscribes to the shadow's `desired` and `delta`
  topics, publishes `reported`, and publishes `get` on every (re)connect to be
  sent the desired state. Keys the backend's shadow does not declare as desired
  attributes are ignored; a `report` of a key it does not declare as a reported
  attribute is refused (logged). `resource "MyApp.DeviceShadow"` picks the
  declaration when the bundle has more than one.
* `MyDevice.call_action(:name, payload, opts \\ [])` — publishes the request
  to the action's topic and, for an action with a reply, waits for it on
  `<topic>/reply/<id>` up to the declared timeout: `{:ok, result}`,
  `{:error, {:action_failed, error}}`, `{:error, :timeout}`,
  `{:error, :unknown_action}`.

* `topics do on_message :notices, &fun/2 end`, `MyDevice.publish(:events,
  payload)`, `MyDevice.subscribe(:name, fun)` / `unsubscribe(:name)` — the
  plain topics the backend declares (`topic "...", as: :events, direction:
  :outbound`), by their `as` name. A device publishes on a topic declared
  `:outbound` or `:bidirectional` and subscribes to one declared `:inbound`
  or `:bidirectional`, with the declared QoS, retain flag and payload format;
  a handler gets the decoded payload and `%{name:, topic:, message:}`. A name
  the bundle does not list is `{:error, :unknown_topic}`, the wrong direction
  `{:error, {:not_publishable | :not_subscribable, direction}}`. An
  `on_message` handler waits for the bundle; `subscribe/2` checks it at once.

When the backend publishes a new bundle, the subscriptions follow it. A format
the device cannot handle (`cbor` without `{:cbor, "~> 1.0"}` in the deps) is
refused with an error in the log when the bundle is applied.

### Trust

Every TLS connection the device makes (enrollment, contract, ingest, MQTT)
verifies the server's certificate chain and its host name; there is no option
to relax that. Trusted are the CA certificates in the `identity` block's
`trust_pem_path`, always, plus those in the trust chain of the last contract
bundle the device verified. That is how a backend rotates its CA: a bundle
signed by a CA the device trusts may introduce another one; a bundle signed by
anyone else is rejected and changes nothing. Certificate revocation lists are
not checked. See `SootDeviceProtocol.Trust`.

## Installer

```bash
mix igniter.install soot_device
```

generates:

* `lib/<app>/device.ex` — a complete device: identity, a shadow handler and
  reports, a `ping` command, and with `--example` (default) the
  `:cpu`, `:memory` and `:disk` batch streams and the immediate
  `:outdoor_temperature` stream of the backend's example streams, fed by a
  generated `<App>.Telemetry.SystemHealth` sampler module. Mobius and health
  detection run with their defaults.
* `lib/<app>/soot_device_config.ex` — reads URLs, serial, enrollment token,
  the MQTT switch (`:mqtt`, on unless `<APP>_MQTT=false`; the broker comes from the contract
  bundle, `:mqtt_host` / `:mqtt_port` override it) and storage settings from
  the application environment and starts the device only on a target (not on
  the host, unless told to).
* tests (`--tests`, default), via `mix soot_device.gen.tests`: a host-side
  suite that boots the generated device against an in-process backend that
  answers `/enroll` and serves a contract bundle as a real backend does, and
  checks the enrolled identity, the contract, the MQTT identity and broker,
  shadow and commands on the bundle's topics, both kinds of telemetry stream,
  Mobius and health; and a QEMU integration suite with its helper.

`--bootstrap-cert` / `--bootstrap-key` / `--trust-pem` copy the device's
bootstrap credentials and the backend's CA certificates into
`rootfs_overlay/etc/soot/`, where the generated device reads them.

### Nerves targets

A project from `mix nerves.new` lists the targets it can build for in
`@all_targets` in `mix.exs`, with one `nerves_system_*` dependency each. The
installer adds the official system that the generator (nerves_bootstrap 1.14
and later) leaves out: `rpi3a`, for the Raspberry Pi 3 A+. Existing entries
are kept, a second run changes nothing, and `--no-targets` turns it off. A
project generated for one target (`mix nerves.new --target ...`) is left as
it is.

After `mix igniter.new my_device --with nerves.new --install soot_device...`
the targets are `bbb`, `mangopi_mq_pro`, `qemu_aarch64`, `rpi`, `rpi0`,
`rpi0_2`, `rpi2`, `rpi3`, `rpi3a`, `rpi4`, `rpi5`, `trellis` and `x86_64`.

`osd32mp1` and `grisp2` are not added. nerves_bootstrap removed them from new
projects in 1.15.3 until their kernels are updated, and their last releases
pin an older toolchain and `nerves_system_br` than the other systems:
with either in `mix.exs`, `mix deps.get` fails to resolve.

For imperative control instead of the DSL, use
`mix igniter.install soot_device_protocol`.

## Development

`mix test` runs the unit suite and an end-to-end test of a DSL device against
an in-process backend. `mix test --only install_e2e` (excluded by default, run
in CI) generates a project with the installer in a temporary directory,
compiles it with warnings as errors and runs its generated tests.

### QEMU

The QEMU helper has one source, `priv/templates/tests/qemu.ex`, which the
generator copies into a project as `<App>.QEMU`. This library is not a
firmware, so booting is tested where there is one: `mix test --only qemu`
(excluded by default) generates a Nerves project for the stock
`nerves_system_qemu_aarch64`, installs into it, builds the firmware and runs
the generated QEMU suite, which boots the image and checks over Erlang
distribution that the application and the device supervisor (Mobius,
enrollment, contract refresh, health) run on the device. It needs the
`nerves_bootstrap` archive, `fwup`, `qemu-system-aarch64` and an SSH public
key in `~/.ssh`, downloads the Nerves system and toolchain on first use, and
takes several minutes without KVM. It is not run in CI.

The helper boots the system's `little_loader.elf` as `mix nerves.gen.qemu`
does, forwards a free host port to the guest's distribution port, and reaches
the device through a `:peer` node started with `-erl_epmd_port`, so it does
not depend on (or collide with) an EPMD running on the host.
