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

  test "boot/1 reports the missing prerequisite instead of starting QEMU", %{qemu: qemu} do
    assert {:error, reason} = qemu.boot(timeout: 1_000)
    assert reason in [:qemu_not_installed, :firmware_not_built]
  end
end
