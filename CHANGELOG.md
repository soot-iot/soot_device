# Changelog

## v0.1.0 — Unreleased

Initial public release. Declarative DSL on top of `soot_device_protocol`.

### Added

* `use SootDevice, contract_url:, enroll_url:, serial:` macro that
  installs the DSL sections via `SootDevice.Extension`.
* `identity do … end` — bootstrap cert/key paths, persistent storage
  backend, enrollment-token environment variable, optional CSR
  subject.
* `shadow do … end` — `on_change` handlers and `report` declarations
  (run by `SootDevice.ShadowReporter`), with optional `base_topic` /
  `qos` / `retain` overrides.
* `commands do … end` — `handle` entries that compile into the
  imperative dispatcher with payload-format hints.
* `telemetry do … end` — per stream: `report :batch | :immediate`,
  `metric` bindings of schema fields to Mobius metrics, `constant`
  columns, and a `sample` that `SootDevice.Sampler` runs. Nonsense
  (a batch stream without metrics, `every:` on an immediate stream,
  an upload interval shorter than the resolution, duplicate fields) is
  a compile error.
* `mobius do … end` — the Mobius instance that stores the device's
  numeric data, started in the device's supervision tree with
  persistence under `/data` and a 5-minute autosave by default.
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
* `mix soot_device.install` and `mix soot_device.gen.tests`.

### Removed (before release)

* The embedded-database telemetry buffer the example and generated
  tests used. Mobius is the on-device store; uploads are Arrow IPC.
* `telemetry` options `retention_rows`, `retention_bytes`,
  `flush_interval_ms`, and stream options `sequence_persist` and
  `fingerprint`, none of which did anything useful.

### Requirements

* Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 / OTP 29.1.3.
