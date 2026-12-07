defmodule SootDevice.QEMUE2ETest do
  @moduledoc """
  The installer in a generated **Nerves** project, on an emulated
  device: `mix nerves.new` for the stock `qemu_aarch64` system, `mix
  soot_device.install`, the generated host tests, a firmware build, and
  the generated QEMU suite, which boots that firmware and checks over
  Erlang distribution that the application and the device supervisor
  (Mobius, enrollment, contract refresh, health) are running on it.

  Tagged `:qemu` and excluded by default:

      mix test --only qemu

  Needs the `nerves_bootstrap` archive, `fwup`, `qemu-system-aarch64`,
  an SSH public key in `~/.ssh` (the Nerves project template insists),
  and network access for the Nerves system and toolchain artifacts
  (about 300 MB the first time, cached under `~/.nerves`). Takes several
  minutes; no KVM is needed.
  """

  use ExUnit.Case, async: false

  import SootDevice.Test.GeneratedProject

  @moduletag :qemu
  @moduletag timeout: :timer.minutes(40)

  @app_name "my_device"

  setup do
    for tool <- ["qemu-system-aarch64", "fwup"] do
      assert System.find_executable(tool), "#{tool} is not installed"
    end

    {archives, 0} = System.cmd("mix", ["archive"], stderr_to_stdout: true)
    assert archives =~ "nerves_bootstrap", "the nerves_bootstrap archive is not installed"

    {:ok, tmp: tmp_dir!("soot_device_qemu_e2e")}
  end

  test "the generated firmware boots in QEMU and runs the device", %{tmp: tmp} do
    project_path = Path.join(tmp, @app_name)
    target = [{"MIX_TARGET", "qemu_aarch64"}, {"MIX_ENV", "test"}]

    # `yes n`: do not fetch deps yet.
    {_, 0} =
      System.cmd("sh", ["-c", "yes n | mix nerves.new #{@app_name} --target qemu_aarch64"],
        cd: tmp,
        stderr_to_stdout: true
      )

    use_current_qemu_system!(project_path)
    add_soot_device_dep!(project_path)

    mix!(["deps.get"], cd: project_path)
    mix!(["soot_device.install", "--yes"], cd: project_path)
    mix!(["deps.get"], cd: project_path)

    host = mix!(["test"], cd: project_path, env: [{"MIX_ENV", "test"}])
    assert host =~ ~r/Result: \d+ passed|, 0 failures/

    mix!(["deps.get"], cd: project_path, env: target)
    firmware = mix!(["firmware"], cd: project_path, env: target)
    assert firmware =~ "Firmware built successfully"

    {output, code} = mix(["test", "--only", "qemu"], cd: project_path, env: [{"MIX_ENV", "test"}])

    assert code == 0, """
    The generated QEMU suite failed.

    --- mix test --only qemu ---
    #{output}
    """

    # the five generated QEMU tests ran, none was skipped
    assert output =~ ~r/Result: 5 passed|5 tests, 0 failures/
  end

  # The project template of an older nerves_bootstrap pins a system
  # release line built for an older OTP; take the current one.
  defp use_current_qemu_system!(project_path) do
    mix_exs = Path.join(project_path, "mix.exs")

    patched =
      mix_exs
      |> File.read!()
      |> String.replace(
        ~r/\{:nerves_system_qemu_aarch64, "[^"]+"/,
        ~s({:nerves_system_qemu_aarch64, ">= 0.5.0")
      )

    File.write!(mix_exs, patched)
  end
end
