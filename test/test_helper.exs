# MobiusSmarts' replay harness: its Watcher tick with a virtual clock.
# It lives in the dependency's test support, so it is loaded from the
# checkout. `SootDevice.Test.HealthReplay` drives it.
Code.require_file(Path.join(Mix.Project.deps_paths()[:mobius_smarts], "test/support/replay.ex"))

ExUnit.start(
  capture_log: true,
  exclude: [
    # Generates a fresh project via `mix new`, runs `mix
    # soot_device.install`, and runs `mix test` inside the generated
    # project. Slow (about a minute); run with `--only install_e2e`.
    :install_e2e,
    # The same in a generated Nerves project, then builds its firmware
    # and boots it in QEMU. Needs nerves_bootstrap, fwup and
    # qemu-system-aarch64; takes several minutes.
    :qemu
  ]
)
