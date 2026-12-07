defmodule SootDevice.InstallE2ETest do
  @moduledoc """
  End-to-end harness for `mix igniter.install soot_device`.

  Generates a fresh `mix new --sup` project, points it at *this*
  `soot_device` checkout via a path-dep, runs the installer (which
  composes `mix soot_device.gen.tests` by default), and finally runs
  `mix test` inside the generated project. The test passes only if
  the generated project compiles without warnings and its scaffolded
  host-side suite passes. That suite boots the generated device against
  an in-process backend: enrollment, contract, MQTT shadow and
  commands, a batch and an immediate telemetry stream, Mobius and
  health.

  Tagged `:install_e2e` and excluded from the default test run by
  `test/test_helper.exs`. Opt in with:

      mix test --only install_e2e

  Takes about a minute; fetching and compiling the generated project's
  dependencies dominates.
  """

  use ExUnit.Case, async: false

  @moduletag :install_e2e
  @moduletag timeout: :timer.minutes(10)

  @app_name "my_device"

  import SootDevice.Test.GeneratedProject

  setup do
    {:ok, tmp: tmp_dir!("soot_device_install_e2e")}
  end

  test "scaffolded host suite passes against a freshly installed soot_device project", %{tmp: tmp} do
    project_path = Path.join(tmp, @app_name)

    mix!(["new", @app_name, "--sup"], cd: tmp)
    add_soot_device_dep!(project_path)
    mix!(["deps.get"], cd: project_path)
    mix!(["soot_device.install", "--yes"], cd: project_path)
    mix!(["deps.get"], cd: project_path)

    {compile_output, compile_code} =
      mix(["compile", "--warnings-as-errors"], cd: project_path, env: [{"MIX_ENV", "test"}])

    assert compile_code == 0, """
    The generated project does not compile cleanly.

    --- mix compile --warnings-as-errors ---
    #{compile_output}
    """

    {output, code} = mix(["test"], cd: project_path, env: [{"MIX_ENV", "test"}])

    assert code == 0, """
    Host-side tests failed in the generated project.

    cwd: #{project_path}

    --- mix test ---
    #{output}
    """

    refute output =~ "warning:", """
    The generated project's tests emit compiler warnings.

    --- mix test ---
    #{output}
    """

    # the device was booted in both generated suites
    assert output =~ ~r/\d+ tests?, 0 failures|Result: \d+ passed/

    for generated <- ["device_test.exs", "telemetry_test.exs"] do
      assert File.read!(Path.join([project_path, "test", @app_name, generated])) =~
               "booted"
    end

    # The scaffolded qemu_test.exs is excluded by default. Verify the
    # generator wrote the file as a sanity check.
    assert File.exists?(Path.join([project_path, "test", @app_name, "qemu_test.exs"])),
           "qemu_test.exs not generated"

    # `--example` (default ON) scaffolds the telemetry test that
    # exercises the samplers, Mobius capture and Arrow encoding.
    assert File.exists?(Path.join([project_path, "test", @app_name, "telemetry_test.exs"])),
           "telemetry_test.exs not generated under --example"

    assert File.exists?(Path.join([project_path, "test/support/qemu.ex"])),
           "qemu.ex helper not generated"

    assert File.exists?(Path.join([project_path, "rel/vm.args.eex"])),
           "rel/vm.args.eex not generated"
  end
end
