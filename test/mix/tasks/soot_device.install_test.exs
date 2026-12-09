defmodule Mix.Tasks.SootDevice.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  describe "info/2" do
    test "exposes the documented option schema" do
      info = Mix.Tasks.SootDevice.Install.info([], nil)
      assert info.group == :soot

      assert info.schema == [
               example: :boolean,
               tests: :boolean,
               targets: :boolean,
               yes: :boolean,
               bootstrap_cert: :string,
               bootstrap_key: :string,
               trust_pem: :string
             ]

      assert info.aliases == [
               y: :yes,
               e: :example,
               c: :bootstrap_cert,
               k: :bootstrap_key,
               t: :trust_pem
             ]

      # gen.tests does the test/QEMU/vm.args/target.exs scaffolding;
      # install composes it by default.
      assert info.composes == ["soot_device.gen.tests"]
    end
  end

  describe "formatter" do
    test "imports :soot_device in .formatter.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_has_patch(".formatter.exs", """
      + |  import_deps: [:soot_device]
      """)
    end

    test "is idempotent on .formatter.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_unchanged(".formatter.exs")
    end
  end

  describe "device DSL module" do
    test "creates lib/<app>/device.ex" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_creates("lib/test/device.ex")
    end

    test "the generated module uses the SootDevice DSL with stub sections" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/device.ex")
      assert diff =~ "use SootDevice"
      assert diff =~ "contract_url:"
      assert diff =~ "enroll_url:"
      assert diff =~ "serial:"
      assert diff =~ "identity do"
      assert diff =~ "shadow do"
      assert diff =~ "commands do"
      assert diff =~ "telemetry do"
    end

    test "the generated device declares no topics, broker or MQTT identity" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/device.ex")
      # (the moduledoc mentions the block; the module has none)
      refute diff =~ ~r/\|  mqtt do/
      refute diff =~ "tenants/"
      refute diff =~ "base_topic"
      refute diff =~ "client_id"
      assert diff =~ ~r/handle[ (]:ping, &__MODULE__\.handle_ping\/2/
      assert diff =~ "contract bundle"
    end

    test "wires :cpu / :memory / :disk telemetry streams under --example (default)" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/device.ex")
      assert diff =~ "stream :cpu do"
      assert diff =~ "Test.Telemetry.SystemHealth.cpu_sample/0"
      assert diff =~ "stream :memory do"
      assert diff =~ "Test.Telemetry.SystemHealth.memory_sample/0"
      assert diff =~ "stream :disk do"
      assert diff =~ "Test.Telemetry.SystemHealth.disk_sample/0"

      # Each is a batch stream binding the backend's field names to
      # Mobius metrics.
      assert diff =~ "report(:batch, every: {5, :minute}, resolution: {1, :minute})"
      assert diff =~ "metric(:load_1m, :last_value)"
      assert diff =~ "metric(:swap_used_bytes, :last_value)"
      assert diff =~ ~s|constant(:mount_point, "/")|
    end

    test "leaves the telemetry block empty under --no-example" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", ["--no-example"])

      diff = diff(result, only: "lib/test/device.ex")
      refute diff =~ "stream :cpu"
      refute diff =~ "stream :memory"
      refute diff =~ "stream :disk"
      assert diff =~ "telemetry do"
      assert diff =~ "# stream :environment do"
      assert diff =~ "#   report :batch"
    end
  end

  describe "system health module" do
    test "creates lib/<app>/telemetry/system_health.ex under --example (default)" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_creates("lib/test/telemetry/system_health.ex")
    end

    test "is not generated under --no-example" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", ["--no-example"])

      diff = diff(result)
      refute diff =~ "lib/test/telemetry/system_health.ex"
    end

    test "exposes cpu_sample/0, memory_sample/0, disk_sample/0 with backend-matching field names" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/telemetry/system_health.ex")

      # Function shape — three samplers, each returning a map.
      assert diff =~ "def cpu_sample"
      assert diff =~ "def memory_sample"
      assert diff =~ "def disk_sample"

      # CPU field names match the backend's default :cpu stream.
      assert diff =~ "load_1m:"
      assert diff =~ "load_5m:"
      assert diff =~ "load_15m:"
      assert diff =~ "user_pct:"
      assert diff =~ "system_pct:"
      assert diff =~ "iowait_pct:"

      # Memory field names match the backend's default :memory stream.
      assert diff =~ "total_bytes:"
      assert diff =~ "used_bytes:"
      assert diff =~ "available_bytes:"
      assert diff =~ "cached_bytes:"
      assert diff =~ "swap_total_bytes:"
      assert diff =~ "swap_used_bytes:"

      # Disk: byte counts only. The mount point is a constant on the
      # stream and :disksup has no inode counts.
      refute diff =~ "mount_point:"
      refute diff =~ "inode_total:"
    end

    test "adds :os_mon to extra_applications under --example" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "mix.exs")
      assert diff =~ ":os_mon"
    end

    test "does not add :os_mon under --no-example" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", ["--no-example"])

      diff = diff(result, only: "mix.exs")
      refute diff =~ ":os_mon"
    end
  end

  describe "Nerves targets" do
    # What `mix nerves.new` (nerves_bootstrap 1.17) writes, shortened.
    @nerves_mix_exs """
    defmodule Test.MixProject do
      use Mix.Project

      @app :test
      @all_targets [
        :bbb,
        :qemu_aarch64,
        :rpi0_2,
        :rpi3,
        :rpi4,
        :x86_64
      ]

      def project do
        [app: @app, version: "0.1.0", deps: deps()]
      end

      def application do
        [extra_applications: [:logger]]
      end

      defp deps do
        [
          {:nerves, "~> 1.13", runtime: false},
          {:nerves_pack, "~> 0.7.1", targets: @all_targets},

          # Dependencies for specific targets
          {:nerves_system_bbb, "~> 2.19", runtime: false, targets: :bbb},
          {:nerves_system_qemu_aarch64, "~> 0.1", runtime: false, targets: :qemu_aarch64},
          {:nerves_system_rpi0_2, "~> 2.0", runtime: false, targets: :rpi0_2},
          {:nerves_system_rpi3, "~> 2.0", runtime: false, targets: :rpi3},
          {:nerves_system_rpi4, "~> 2.0", runtime: false, targets: :rpi4},
          {:nerves_system_x86_64, "~> 1.24", runtime: false, targets: :x86_64}
        ]
      end
    end
    """

    defp mix_exs(igniter) do
      igniter.rewrite |> Rewrite.source!("mix.exs") |> Rewrite.Source.get(:content)
    end

    test "adds rpi3a and its system to a multi-target Nerves project, in order" do
      content =
        test_project(files: %{"mix.exs" => @nerves_mix_exs})
        |> Igniter.compose_task("soot_device.install", [])
        |> mix_exs()

      assert content =~ ~r/:rpi3,\n\s+:rpi3a,\n\s+:rpi4,/

      assert content =~
               ~r/targets: :rpi3\},\n\s+\{:nerves_system_rpi3a, "~> 2\.0", runtime: false, targets: :rpi3a\},\n\s+\{:nerves_system_rpi4,/

      # Everything that was there still is, and the file is valid Elixir.
      for target <- ~w(bbb qemu_aarch64 rpi0_2 rpi3 rpi4 x86_64) do
        assert content =~ "{:nerves_system_#{target}, "
      end

      assert content =~ "# Dependencies for specific targets"
      assert {:ok, _} = Code.string_to_quoted(content)
    end

    test "appends when no existing target sorts after it" do
      mix_exs =
        @nerves_mix_exs
        |> String.replace(~r/\n\s+:rpi4,\n\s+:x86_64/, "")
        |> String.replace(~r/,\n\s+\{:nerves_system_rpi4.*\n.*x86_64\}/, "")

      refute mix_exs =~ "rpi4"
      refute mix_exs =~ "x86_64"

      content =
        test_project(files: %{"mix.exs" => mix_exs})
        |> Igniter.compose_task("soot_device.install", [])
        |> mix_exs()

      assert content =~ ~r/:rpi3,\n\s+:rpi3a\n\s+\]/

      assert content =~
               ~r/targets: :rpi3\},\n\s+\{:nerves_system_rpi3a, "~> 2\.0", runtime: false, targets: :rpi3a\}\n\s+\]/
    end

    test "is idempotent" do
      test_project(files: %{"mix.exs" => @nerves_mix_exs})
      |> Igniter.compose_task("soot_device.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_unchanged("mix.exs")
    end

    test "keeps a system dependency the operator already declared" do
      mix_exs =
        String.replace(
          @nerves_mix_exs,
          ~s({:nerves_system_rpi4, "~> 2.0", runtime: false, targets: :rpi4},),
          ~s({:nerves_system_rpi4, "~> 2.0", runtime: false, targets: :rpi4},\n) <>
            ~s(      {:nerves_system_rpi3a, "~> 2.2", runtime: false, targets: :rpi3a},)
        )

      content =
        test_project(files: %{"mix.exs" => mix_exs})
        |> Igniter.compose_task("soot_device.install", [])
        |> mix_exs()

      assert content =~ ~s({:nerves_system_rpi3a, "~> 2.2", runtime: false, targets: :rpi3a})
      refute content =~ ~s({:nerves_system_rpi3a, "~> 2.0")
      assert content =~ ~r/:rpi3,\n\s+:rpi3a,/
    end

    test "leaves a single-target project alone" do
      mix_exs =
        @nerves_mix_exs
        |> String.replace(~r/@all_targets \[.*?\]/s, "@all_targets [:qemu_aarch64]")

      content =
        test_project(files: %{"mix.exs" => mix_exs})
        |> Igniter.compose_task("soot_device.install", [])
        |> mix_exs()

      refute content =~ "rpi3a"
    end

    test "leaves a project that is not a Nerves project alone" do
      content =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])
        |> mix_exs()

      refute content =~ "rpi3a"
      refute content =~ "all_targets"
    end

    test "--no-targets leaves mix.exs targets as they are" do
      content =
        test_project(files: %{"mix.exs" => @nerves_mix_exs})
        |> Igniter.compose_task("soot_device.install", ["--no-targets"])
        |> mix_exs()

      refute content =~ "rpi3a"
    end
  end

  describe "config helper module" do
    test "creates lib/<app>/soot_device_config.ex" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_creates("lib/test/soot_device_config.ex")
    end

    test "the generated module exposes device_opts/1" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/soot_device_config.ex")
      assert diff =~ "def device_opts"
      assert diff =~ "fetch!(:contract_url)"
      assert diff =~ "fetch!(:enroll_url)"
      assert diff =~ "fetch!(:serial)"
    end
  end

  describe "config seed" do
    test "seeds :contract_url, :enroll_url, :serial, storage, persistence_dir" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "contract_url:"
      assert diff =~ "enroll_url:"
      assert diff =~ "serial:"
      assert diff =~ "operational_storage:"
      assert diff =~ "persistence_dir:"
      assert diff =~ "TEST_CONTRACT_URL"
    end

    test "seeds the MQTT switch, off by default, and the broker overrides" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ ~s|mqtt: System.get_env("TEST_MQTT", "false") == "true"|
      assert diff =~ ~s|mqtt_host: System.get_env("TEST_MQTT_HOST")|
      assert diff =~ ~s|mqtt_port: System.get_env("TEST_MQTT_PORT")|
    end

    test "is idempotent on config.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_unchanged("config/config.exs")
    end
  end

  describe "supervision tree" do
    test "adds <App>.Device to the application" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result)
      assert diff =~ "Test.Device"
      assert diff =~ "Test.SootDeviceConfig.device_opts()"
    end

    test "is idempotent on the application module" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_unchanged("lib/test/application.ex")
    end
  end

  describe "next-steps notice" do
    test "always emits a soot_device installed notice" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "soot_device installed"))
    end

    test "mentions the scaffolded QEMU helper and the :qemu tag convention" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      notices = Enum.join(igniter.notices, "\n")
      # See the QEMU scaffolding tests for why the path lacks the
      # repeated app segment. Tests-default composition surfaces the
      # qemu helper path + tag convention through the gen.tests
      # notice, but the install notice still mentions both for the
      # tests-on case.
      assert notices =~ "test/support/qemu.ex"
      assert notices =~ ":qemu"
      assert notices =~ "MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware"
    end

    test "skips test scaffolding when --no-tests is set" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", ["--no-tests"])

      diff = diff(igniter)
      refute diff =~ "test/support/qemu.ex"
      refute diff =~ "rel/vm.args.eex"
      refute diff =~ "test/test/device_test.exs"
      refute diff =~ "test/test/qemu_test.exs"

      notices = Enum.join(igniter.notices, "\n")
      assert notices =~ "soot_device.gen.tests"
    end
  end

  describe "QEMU test helper scaffolding (composed via gen.tests)" do
    # `proper_location` with `module_location: :outside_matching_folder`
    # (the default) strips the app prefix when it matches the source
    # folder's parent, so `Test.QEMU` under `test/support` lands at
    # `test/support/qemu.ex` rather than `test/support/test/qemu.ex`.
    # The tests below run against `soot_device.install` so we verify
    # the install → gen.tests composition wires the scaffold up
    # end-to-end.
    test "creates test/support/qemu.ex" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_creates("test/support/qemu.ex")
    end

    test "scaffolded module is namespaced under the operator's app" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "test/support/qemu.ex")
      assert diff =~ "defmodule Test.QEMU"
      assert diff =~ "@spec available?()"
      assert diff =~ "@spec boot(keyword())"
      assert diff =~ "@spec rpc"
      assert diff =~ "qemu-system-aarch64"
      # no host EPMD and no fixed host port: a peer node dials the
      # forwarded distribution port directly
      assert diff =~ "-erl_epmd_port"
      assert diff =~ "little_loader.elf"
      refute diff =~ "4369"
    end

    test "scaffolded helper is operator-owned (idempotent skip on re-run)" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", [])
      |> assert_unchanged("test/support/qemu.ex")
    end
  end

  describe "bootstrap credential baking" do
    @tmp Path.join(System.tmp_dir!(), "soot_device_install_bootstrap_test")

    setup do
      File.rm_rf!(@tmp)
      File.mkdir_p!(@tmp)
      on_exit(fn -> File.rm_rf!(@tmp) end)
      :ok
    end

    defp write_pem!(name, contents) do
      path = Path.join(@tmp, name)
      File.write!(path, contents)
      path
    end

    test "device.ex reads bootstrap credentials and the trust chain from /etc/soot/" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      diff = diff(result, only: "lib/test/device.ex")
      assert diff =~ ~s|bootstrap_cert_path("/etc/soot/bootstrap.pem")|
      assert diff =~ ~s|bootstrap_key_path("/etc/soot/bootstrap.key")|
      assert diff =~ ~s|trust_pem_path("/etc/soot/trust.pem")|
      # paths in the DSL are compile-time values, not environment lookups
      refute diff =~ "System.get_env"
    end

    test "without --bootstrap-cert flags, no rootfs_overlay files are baked" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      assert {:error, %Rewrite.Error{reason: :nosource}} =
               Rewrite.source(result.rewrite, "rootfs_overlay/etc/soot/bootstrap.pem")

      assert {:error, %Rewrite.Error{reason: :nosource}} =
               Rewrite.source(result.rewrite, "rootfs_overlay/etc/soot/bootstrap.key")
    end

    test "with --bootstrap-cert and --bootstrap-key, bakes both into rootfs_overlay" do
      cert_path =
        write_pem!(
          "bootstrap.pem",
          "-----BEGIN CERTIFICATE-----\nFAKECERT\n-----END CERTIFICATE-----\n"
        )

      key_path =
        write_pem!(
          "bootstrap.key",
          "-----BEGIN PRIVATE KEY-----\nFAKEKEY\n-----END PRIVATE KEY-----\n"
        )

      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [
          "--bootstrap-cert",
          cert_path,
          "--bootstrap-key",
          key_path
        ])

      assert_creates(result, "rootfs_overlay/etc/soot/bootstrap.pem")
      assert_creates(result, "rootfs_overlay/etc/soot/bootstrap.key")

      cert_diff = diff(result, only: "rootfs_overlay/etc/soot/bootstrap.pem")
      assert cert_diff =~ "BEGIN CERTIFICATE"
      assert cert_diff =~ "FAKECERT"

      key_diff = diff(result, only: "rootfs_overlay/etc/soot/bootstrap.key")
      assert key_diff =~ "BEGIN PRIVATE KEY"
      assert key_diff =~ "FAKEKEY"
    end

    test "--trust-pem bakes the trust chain into rootfs_overlay" do
      trust_path =
        write_pem!("ca.pem", "-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n")

      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", ["--trust-pem", trust_path])

      assert_creates(result, "rootfs_overlay/etc/soot/trust.pem")
      assert diff(result, only: "rootfs_overlay/etc/soot/trust.pem") =~ "CA"

      notices = Enum.join(result.notices, "\n")
      assert notices =~ "`trust.pem` — baked in"
      assert notices =~ "`bootstrap.pem` — NOT provided"
    end

    test "warns when only one of --bootstrap-cert / --bootstrap-key is given" do
      cert_path = write_pem!("bootstrap.pem", "x")

      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [
          "--bootstrap-cert",
          cert_path
        ])

      assert Enum.any?(
               igniter.warnings,
               &(&1 =~ "must be passed together")
             )
    end

    test "raises when --bootstrap-cert path does not exist" do
      assert_raise Mix.Error, ~r/does not exist/, fn ->
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [
          "--bootstrap-cert",
          Path.join(@tmp, "nope.pem"),
          "--bootstrap-key",
          Path.join(@tmp, "nope.key")
        ])
      end
    end

    test "a re-run with credentials bakes them into an existing project" do
      cert_path = write_pem!("bootstrap.pem", "cert-late")
      key_path = write_pem!("bootstrap.key", "key-late")

      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])
        |> apply_igniter!()
        |> Igniter.compose_task("soot_device.install", [
          "--bootstrap-cert",
          cert_path,
          "--bootstrap-key",
          key_path
        ])

      assert igniter.issues == []

      igniter
      |> assert_creates("rootfs_overlay/etc/soot/bootstrap.pem")
      |> assert_creates("rootfs_overlay/etc/soot/bootstrap.key")
      |> assert_unchanged("lib/test/device.ex")
    end

    test "is idempotent on rootfs_overlay files (operator-owned)" do
      cert_path = write_pem!("bootstrap.pem", "cert-v1")
      key_path = write_pem!("bootstrap.key", "key-v1")

      argv = [
        "--bootstrap-cert",
        cert_path,
        "--bootstrap-key",
        key_path
      ]

      test_project(files: %{})
      |> Igniter.compose_task("soot_device.install", argv)
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device.install", argv)
      |> assert_unchanged("rootfs_overlay/etc/soot/bootstrap.pem")
    end

    test "next-steps notice reflects whether credentials were baked" do
      cert_path = write_pem!("bootstrap.pem", "x")
      key_path = write_pem!("bootstrap.key", "y")

      with_baked =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [
          "--bootstrap-cert",
          cert_path,
          "--bootstrap-key",
          key_path
        ])

      without_baked =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device.install", [])

      baked_notices = Enum.join(with_baked.notices, "\n")
      bare_notices = Enum.join(without_baked.notices, "\n")

      assert baked_notices =~ "`bootstrap.pem` — baked in"
      assert baked_notices =~ "`bootstrap.key` — baked in"
      assert baked_notices =~ "`trust.pem` — NOT provided"
      assert bare_notices =~ "`bootstrap.pem` — NOT provided"
    end
  end
end
