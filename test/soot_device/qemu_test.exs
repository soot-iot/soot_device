defmodule SootDevice.QEMUTest do
  @moduledoc """
  The QEMU boot/RPC helper that `mix soot_device.gen.tests` scaffolds
  into a device project. `priv/templates/tests/qemu.ex` is its only
  source; it is compiled here as it ships (module `MyDevice.QEMU`).

  This library is not a firmware, so nothing can be booted from here:
  these tests cover the helper's prerequisite checks. Booting is tested
  where there is a firmware: in a generated Nerves project
  (`test/integration/qemu_e2e_test.exs`, tag `:qemu`).
  """

  use ExUnit.Case, async: false

  @template Path.expand("../../priv/templates/tests/qemu.ex", __DIR__)

  setup_all do
    [{module, _bytecode} | _] = Code.compile_file(@template)
    %{qemu: module}
  end

  test "the template defines the placeholder module the generator rewrites", %{qemu: qemu} do
    assert qemu == MyDevice.QEMU
    assert function_exported?(qemu, :boot, 1)
    assert function_exported?(qemu, :rpc, 4)
    assert function_exported?(qemu, :stop, 1)
    assert function_exported?(qemu, :bootloader_path, 0)
  end

  test "available?/0 names the missing prerequisite", %{qemu: qemu} do
    result = qemu.available?()

    cond do
      System.find_executable("qemu-system-aarch64") == nil ->
        assert result == {:error, :qemu_not_installed}

      qemu.firmware_image_path() == nil ->
        assert result == {:error, :firmware_not_built}

      true ->
        assert result in [:ok, {:error, :bootloader_not_found}]
    end
  end

  test "firmware_image_path/0 is nil where no firmware was built", %{qemu: qemu} do
    # the soot_device checkout itself never has a Nerves image
    assert qemu.firmware_image_path() == nil
  end

  test "firmware_image_path/0 takes the newest firmware, not the newest image", %{qemu: qemu} do
    # A dev build was booted earlier (QEMU writes to its image, so it
    # is the newest file); the firmware was then rebuilt with
    # MIX_ENV=test and converted.
    tmp = Path.join(System.tmp_dir!(), "soot_device_qemu_#{System.unique_integer([:positive])}")
    dev = Path.join(tmp, "_build/qemu_aarch64_dev/nerves/images")
    test = Path.join(tmp, "_build/qemu_aarch64_test/nerves/images")
    File.mkdir_p!(dev)
    File.mkdir_p!(test)
    on_exit(fn -> File.rm_rf!(tmp) end)

    for {path, time} <- [
          {Path.join(dev, "my_device.fw"), {{2026, 1, 1}, {0, 0, 0}}},
          {Path.join(test, "my_device.fw"), {{2026, 1, 2}, {0, 0, 0}}},
          {Path.join(test, "my_device.img"), {{2026, 1, 3}, {0, 0, 0}}},
          {Path.join(dev, "my_device.img"), {{2026, 1, 4}, {0, 0, 0}}}
        ] do
      File.write!(path, "")
      File.touch!(path, time)
    end

    image = File.cd!(tmp, fn -> qemu.firmware_image_path() end)

    if System.find_executable("fwup") do
      assert image == "_build/qemu_aarch64_test/nerves/images/my_device.img"
    else
      # nothing can convert a firmware here: the newest image there is
      assert image == "_build/qemu_aarch64_dev/nerves/images/my_device.img"
    end
  end

  test "boot/1 reports the missing prerequisite instead of starting QEMU", %{qemu: qemu} do
    assert {:error, reason} = qemu.boot(timeout: 1_000)
    assert reason in [:qemu_not_installed, :firmware_not_built]
  end
end
