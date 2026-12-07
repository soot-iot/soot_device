defmodule SootDevice.Test.GeneratedProject do
  @moduledoc """
  Helpers for the suites that run the installer against a freshly
  generated project (`test/integration/`).
  """

  import ExUnit.Assertions

  @doc "A fresh temporary directory, removed when the test exits."
  def tmp_dir!(prefix) do
    tmp = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(tmp) end)
    tmp
  end

  @doc "Run `mix <args>` in `cd`; flunk with the output if it fails. Returns the output."
  def mix!(args, opts) do
    cd = Keyword.fetch!(opts, :cd)
    {output, code} = mix(args, opts)

    if code != 0 do
      flunk("""
      `mix #{Enum.join(args, " ")}` failed (exit #{code}).

      cwd: #{cd}

      --- output ---
      #{output}
      """)
    end

    output
  end

  @doc "Run `mix <args>` in `cd`. Returns `{output, exit_code}`."
  def mix(args, opts) do
    System.cmd("mix", args,
      cd: Keyword.fetch!(opts, :cd),
      env: Keyword.get(opts, :env, []),
      stderr_to_stdout: true
    )
  end

  @doc """
  Add `{:soot_device, path: <this checkout>, override: true}` and
  `{:igniter, "~> 0.9"}` to the deps in `project_path/mix.exs`, so the
  generated project runs the installer from this checkout. Igniter is
  needed in the project because `mix soot_device.install` is an Igniter
  task.
  """
  def add_soot_device_dep!(project_path) do
    mix_exs = Path.join(project_path, "mix.exs")
    contents = File.read!(mix_exs)

    deps = """
    defp deps do
          [
            {:soot_device, path: #{inspect(File.cwd!())}, override: true},
            {:igniter, "~> 0.9"},
    """

    patched =
      String.replace(contents, ~r/defp deps do\s*\[/, String.trim_trailing(deps), global: false)

    assert patched != contents, "could not find `defp deps do [` in #{mix_exs}"
    File.write!(mix_exs, patched)
    mix!(["format", "mix.exs"], cd: project_path)
    :ok
  end
end
