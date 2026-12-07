# Default test scaffolding templates

Source files copied verbatim (with module-name substitution) into an
operator's project by `mix soot_device.gen.tests`. The generator is
composed by default from `mix igniter.install soot_device`, so a
freshly-installed device project ships with this suite.

These files **do not compile** as part of the `soot_device` library —
they live in `priv/` so they can be authored and reviewed as plain
Elixir rather than as strings inside an Igniter task. Once copied
into the operator's project, the placeholders are rewritten to the
operator's module / atom and the result is valid Elixir.

## Placeholder names

The igniter rewrites these tokens at copy time:

| Token         | Replaced with                                     |
| ------------- | ------------------------------------------------- |
| `MyDevice`    | Operator's app module (e.g., `MyIotDevice`)       |
| `:my_device`  | Operator's app atom (e.g., `:my_iot_device`)      |

Substitution preserves substring boundaries — both tokens are
distinctive enough that there are no collisions across the templates.

## What's covered

- `device_test.exs` — host-side tests for `<App>.Device`. Boots the
  device against `SootDeviceProtocol.Test.Backend` and an in-memory
  MQTT transport and checks enrollment, the contract bundle, the
  shadow handler and reports, the `ping` command, Mobius and health;
  then the static shape of the DSL module and `<App>.SootDeviceConfig`.
  Run with `mix test`.

- `telemetry_test.exs` — copied only under `--example`. Covers the
  `<App>.Telemetry.SystemHealth` samplers, the stream declarations in
  `<App>.Device`, the capture of a sample in Mobius, the Arrow encoding
  of a row, and uploads from the booted device: a `:cpu` batch and an
  immediate `:outdoor_temperature` row. Run with `mix test`.

- `qemu_test.exs` — QEMU integration tests tagged `@moduletag :qemu`.
  Boots the firmware image, connects to it over Erlang distribution,
  and asserts that the operator's application and the device
  supervisor (Mobius, enrollment, contract refresh, health) run on the
  device. Run with `mix test --include qemu` after building the
  firmware (`MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware`).

- `qemu.ex` — `<App>.QEMU` helper that the QEMU integration test
  uses. Locates the firmware image and the Nerves system's
  `little_loader.elf`, launches `qemu-system-aarch64` with user-mode
  networking and a forward from a free host port to the guest's
  distribution port, reaches the device through a `:peer` node (no
  EPMD involved), and exposes `boot/1`, `stop/1`, and `rpc/4`. This
  file is the helper's only source; `soot_device`'s own tests compile
  it from here.

- `vm_args.eex` — `rel/vm.args.eex` baking long-name distribution
  + the cookie into the firmware so the QEMU test process can
  connect. Generated only when the operator does not already have
  one (Nerves systems bundle a default that omits distribution).

## What gets patched

In addition to creating new files, the generator patches:

- `config/target.exs` (Nerves projects only) — pins
  `inet_dist_listen_min/max` to `9100` so the QEMU port forward
  matches the Erlang distribution port.

- `test/test_helper.exs` — replaces a bare `ExUnit.start()` with
  `ExUnit.start(exclude: [:qemu])` so QEMU tests skip cleanly when
  no firmware image is built.

The generator is idempotent: re-running it skips files that already
exist (operators own them post-install).
