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
