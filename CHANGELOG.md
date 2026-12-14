# Changelog

## v0.1.0 — Unreleased

Initial public release. Declarative DSL on top of `soot_device_protocol`.

### MQTT is on

* `emqtt` now comes with `soot_device_protocol` (built without QUIC, so
  without a NIF); a device project no longer adds it. Every device
  starts the MQTT client unless started with `mqtt: false`, and the
  check that refused to start a device without the client is gone.
* `mix soot_device.install`: the generated project has MQTT on
  (`config :my_device, mqtt:` reads `<APP>_MQTT`, default `"true"`).
  Shadow, the `ping` command and actions run against the broker the
  contract bundle names without further setup. Verified from
  `qemu_aarch64` firmware against Mosquitto with client certificates.
* `mqtt_connected?/0` and `shadow/0` on the device module
  (`SootDevice.mqtt_connected?/1`, `SootDevice.shadow/1`): whether the
  device is connected to the broker, and the reported shadow state as
  the device holds it.

### Health detection that leaves `:learning`

On a Raspberry Pi 3 A+ the watched self-metrics stayed in `detection:
:learning` with a count that kept starting again. The recorded series is
now a test fixture (`test/fixtures/health/rpi3a_idle.csv`) and the tests
replay it through MobiusSmarts.

* MobiusSmarts sizes every threshold from a metric's own window-to-window
  noise. An idle BEAM's process count has next to none (one more process
  was a change of level) and its memory moves in garbage-collection
  steps, so for hours neither got a baseline, and the one the process
  count did get put the device at `level: :degraded` over a single
  extra process. A `watch` now takes
  `tolerance: {:relative, 0.1}` or `{:absolute, 0.5}`, the size of
  change worth reporting, and the watched self-metrics have one each
  (`SootDevice.SelfMetrics.tolerances/0`: memory 10 %, process count
  5 %, run queue 0.25). Replayed on the recording, the process count
  and the run queue are watched 60 minutes after boot and memory
  within two and a quarter hours, nothing is reported, and an injected
  leak, step or busy run queue is.
* The tolerance is applied in `SootDevice.Health.Source`, the data
  source MobiusSmarts now reads through: it moves every window average
  the detectors see up or down by the tolerance in a fixed balanced
  pattern, which makes the tolerance the metric's noise. Stored and
  uploaded data are untouched. This is a workaround for a setting
  MobiusSmarts lacks and is to be removed when it has one.
* `health/0` adds an `:explanation` sentence to every metric entry
  ("Learning: the level changed 8 min ago and the count started again
  (2 restarts so far). It needs 60 min without a change, so not before
  52 min from now."). `SootDevice.Health` documents the status fields:
  `windows` is what has to reach `needed`, `seen` is not; `eta_s` is the
  earliest possible time.
* A `watch` of a self-metric replaces the default entry instead of
  watching the metric twice.
* The README says what to expect after boot and what a restart costs:
  baselines are kept in memory and fitted again from the saved Mobius
  history.

### Generated QEMU helper boots the newest firmware

* `<App>.QEMU.firmware_image_path/0` (scaffolded by
  `mix soot_device.gen.tests`) preferred any existing `.img` over a
  newer `.fw`. After one boot of a firmware built without
  `MIX_ENV=test` (no distribution, so the tests fail with
  `:node_did_not_appear`), a correct rebuild was never picked up. It
  now converts and boots the newest `.fw`. The generated
  `qemu_test.exs` names the right build command
  (`MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware`). Existing
  projects: delete `_build/qemu_aarch64_*/nerves/images/*.img`, or
  copy the function from `priv/templates/tests/qemu.ex`.

### Installer adds the Raspberry Pi 3 A+ target

* `mix nerves.new` stopped listing `rpi3a` in new projects
  (nerves_bootstrap 1.14 replaced it with `rpi0_2`), so a generated
  device project could not be built for a Raspberry Pi 3 A+ without
  editing `mix.exs`. `mix soot_device.install` now adds `:rpi3a` to
  `@all_targets` and `{:nerves_system_rpi3a, "~> 2.0", runtime: false,
  targets: :rpi3a}` to the dependencies of a multi-target Nerves
  project, next to their neighbours. Entries already there are kept,
  and a re-run changes nothing. `--no-targets` skips it; a project
  generated with `mix nerves.new --target ...` is not touched.
* `osd32mp1` and `grisp2` stay out: upstream removed them from new
  projects (nerves_bootstrap 1.15.3), and their last releases pin an
  older toolchain and `nerves_system_br` than the current systems, so
  `mix deps.get` cannot resolve them side by side.

### Installer can be re-run on an existing project

* `mix soot_device.install` no longer fails with "File already exists"
  when the device, config and sampler modules are already there, so
  `--bootstrap-cert` / `--bootstrap-key` / `--trust-pem` can be given
  on a later run to bake credentials into a project that was generated
  without them.

### Plain topics; no silent start without an MQTT client

* New `topics` section (`on_message :name, &handler/2`) and
  `publish/2,3`, `subscribe/2`, `unsubscribe/1` on the device module
  (`SootDevice.publish/4`, `subscribe/3`, `unsubscribe/2`) for the
  `topic` declarations of the contract bundle's `topics.json`, by
  their `as` name, in the declared direction, with the declared QoS,
  retain flag and payload format. Names the bundle does not list are
  refused (`SootDeviceProtocol.Topics`).
* A device that declares a shadow, commands, topic handlers or a broker
  no longer starts when the `:emqtt` client is missing (it used to log
  an error and stay disconnected): `child_specs/2` / `start_link/2`
  raise an `ArgumentError` that says to add `{:emqtt, "~> 1.16"}`.
  `mqtt: false` runs it without MQTT; `mqtt: [transport: Mod]` uses
  another client.
* Contract refresh and telemetry upload wait for enrollment (no request
  without an operational certificate), and the HTTP client never reuses
  a TLS connection across a change of client certificate; see
  soot_device_protocol.

### MQTT identity and topics come from the backend

* The device connects with client id = device id and username = tenant
  id (from enrollment), to the broker of the contract bundle's
  `broker.json`. The `mqtt` block only overrides (`host`, `port`,
  `tls`, `trust_pem_path`, `keepalive`); `client_id` is gone, `tls?` is
  now `tls`, `port` has no default of its own. A device needs no `mqtt`
  block.
* `shadow`, `commands` take topics, QoS, retain flags and payload
  formats from the bundle (`shadow.json`, `commands.json`). Removed:
  the `tenants/_/devices/<serial>/...` defaults, `base_topic` / `qos` /
  `retain` in `shadow`, `topic:` / `payload_format:` / `qos:` on
  `handle`. New: `resource` in `shadow`. Subscriptions follow every new
  bundle.
* `call_action/2,3` on the device module (`SootDevice.call_action/4`)
  calls an action the backend serves.
* `identity`'s `subject` is gone: the backend ignores the CSR subject.
* Trust anchors: the `identity` trust PEM plus the CA certificates of
  the last verified bundle's trust chain.
* The installer's generated device, config helper (`:mqtt` switch) and
  tests follow; the generated tests run against the real bundle shapes
  and enroll response.

### Added

* `use SootDevice, contract_url:, enroll_url:, serial:` macro that
  installs the DSL sections via `SootDevice.Extension`.
* `identity do … end` — bootstrap cert/key paths, persistent storage
  backend, enrollment-token environment variable.
* `mqtt do … end` — overrides for the broker (`host`, `port`, `tls`,
  optional trust PEM). The device connects with its enrolled
  certificate, verifies the broker's chain and host name, reconnects
  and re-subscribes, so a device with `shadow` / `commands` blocks runs
  without hand wiring. The `:mqtt` start option is merged over the
  block.
* `shadow do … end` — `on_change` handlers and `report` declarations
  (run by `SootDevice.ShadowReporter`).
* `commands do … end` — `handle` entries, matched by name to the
  backend's commands.
* `telemetry do … end` — per stream: `report :batch | :immediate`,
  `metric` bindings of schema fields to Mobius metrics, `constant`
  columns, and a `sample` that `SootDevice.Sampler` runs. Nonsense
  (a batch stream without metrics, `every:` on an immediate stream,
  an upload interval shorter than the resolution, duplicate fields) is
  a compile error. A `:last_value` metric yields a value only while it
  is reported (`max_age:`, default the stream's resolution); a stale
  one becomes null or the row is skipped.
* `mobius do … end` — the Mobius instance that stores the device's
  numeric data, started in the device's supervision tree with
  persistence under `/data` and a 15-minute autosave by default, and
  with a clock (NervesTime when present) so that data recorded before
  time sync is re-stamped instead of uploaded with boot-time
  timestamps; nothing is uploaded until the clock is set.
  `SootDevice.SelfMetrics` records a small set of BEAM measurements in
  it.
* `health do … end` — MobiusSmarts, started by default with a tame
  configuration over the self-metrics; `SootDevice.health/1` returns
  its status.
* `MyDevice.report/2`, `MyDevice.measure/2`, `MyDevice.health/0`.
* `SootDevice.Info` introspection helpers.
* `SootDevice.Runtime.{child_spec, child_specs, start_link}/2` — expand
  the DSL into a `:rest_for_one` tree of Mobius, the
  `SootDeviceProtocol.*` components (wired so the contract bundle
  configures the telemetry streams), samplers and MobiusSmarts.
* `mix soot_device.install` and `mix soot_device.gen.tests`. The
  generated device is complete (enrollment, contract, MQTT with a
  shadow handler and a command, one immediate and three batch streams,
  Mobius, health) and its generated tests boot it against
  `SootDeviceProtocol.Test.Backend`. `--trust-pem` bakes the trust
  chain next to the bootstrap credentials.
* The generated QEMU helper works with the stock
  `nerves_system_qemu_aarch64`: it boots the system's
  `little_loader.elf`, and reaches the device through a `:peer` node
  on a free forwarded port instead of sharing the guest's EPMD on the
  host's port 4369 (which failed whenever the host ran an EPMD). The
  helper has one source, `priv/templates/tests/qemu.ex`.
  `mix test --only qemu` builds a firmware in a generated Nerves
  project and runs the generated QEMU suite against it.
* Identity files that do not exist are logged and treated as absent
  instead of stopping the device; `:bootstrap_cert` / `:bootstrap_key`
  start options take the PEMs directly.

### Removed (before release)

* The embedded-database telemetry buffer the example and generated
  tests used. Mobius is the on-device store; uploads are Arrow IPC.
* `telemetry` options `retention_rows`, `retention_bytes`,
  `flush_interval_ms`, and stream options `sequence_persist` and
  `fingerprint`, none of which did anything useful.

### Requirements

* Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 / OTP 29.1.3.
