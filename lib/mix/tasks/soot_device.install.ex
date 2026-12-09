defmodule Mix.Tasks.SootDevice.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs the soot_device declarative DSL into a project"
  end

  def example do
    "mix igniter.install soot_device"
  end

  def long_doc do
    """
    #{short_doc()}

    Generates a `<App>.Device` module that uses the `SootDevice` DSL, a
    `<App>.SootDeviceConfig` helper that feeds it runtime configuration,
    and wires the device into the application supervision tree.

    The generated device is complete: it enrolls with its bootstrap
    certificate, keeps the contract bundle fresh, connects (once MQTT
    is switched on) to the broker the bundle names as the device
    enrollment made it, and runs a shadow handler, shadow reports and a
    `ping` command on the topics the bundle declares, uploads
    telemetry, stores its numeric data in Mobius and watches its own
    health with MobiusSmarts. The generated tests boot it against an
    in-process backend that serves the real contract to show that.

    Use this installer for the declarative DSL on top of
    `soot_device_protocol`. For imperative control over
    enrollment/contract/MQTT/shadow/commands/telemetry, use
    `mix igniter.install soot_device_protocol` instead. The two
    installers are alternatives.

    ## Example

    ```bash
    mix nerves.new my_device --target qemu_aarch64
    cd my_device
    # add {:soot_device, "~> 0.1"} (or path:) to deps
    mix deps.get
    #{example()}
    ```

    ## Options

      * `--example` / `--no-example` — when set (default: ON),
        generates a `<App>.Telemetry.SystemHealth` module that samples
        CPU load + utilization, memory, and disk usage on Linux /
        Nerves targets, and declares four telemetry streams in the
        generated device module: `:cpu`, `:memory` and `:disk` are
        batch streams that sample it into Mobius and upload one row per
        minute (per five minutes for disk); `:outdoor_temperature` is
        an immediate stream fed by `<App>.Device.report_weather/3`.
        Names and fields match the example streams of
        `mix soot_telemetry.install`. Pass `--no-example` to leave the
        `telemetry do … end` block empty.
      * `--tests` / `--no-tests` — when set (default: ON), composes
        `mix soot_device.gen.tests` to scaffold a default ExUnit
        suite (host + QEMU integration tests, `<App>.QEMU` helper,
        `rel/vm.args.eex`, `config/target.exs` distribution pin,
        `test_helper.exs` patch). Pass `--no-tests` for a bare
        install.
      * `--targets` / `--no-targets` — when set (default: ON) and the
        project is a multi-target Nerves project (what `mix nerves.new`
        generates without `--target`), adds the official Nerves systems
        the generator leaves out: currently `rpi3a` (Raspberry Pi
        3 A+), as a target in `@all_targets` plus its
        `nerves_system_rpi3a` dependency. A project generated for a
        single target (`mix nerves.new --target ...`) is left as it is.
      * `--bootstrap-cert <path>` / `--bootstrap-key <path>` — copy the
        device's bootstrap credentials into `rootfs_overlay/etc/soot/`,
        where the generated `identity` block reads them.
      * `--trust-pem <path>` — likewise for the backend's CA
        certificates (`rootfs_overlay/etc/soot/trust.pem`).
      * `--yes` — answer "yes" to dependency-fetching prompts.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.SootDevice.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :soot,
        example: __MODULE__.Docs.example(),
        only: nil,
        composes: ["soot_device.gen.tests"],
        schema: [
          example: :boolean,
          tests: :boolean,
          targets: :boolean,
          yes: :boolean,
          bootstrap_cert: :string,
          bootstrap_key: :string,
          trust_pem: :string
        ],
        defaults: [example: true, tests: true, targets: true, yes: false],
        aliases: [y: :yes, e: :example, c: :bootstrap_cert, k: :bootstrap_key, t: :trust_pem]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      options = igniter.args.options
      app_name = Igniter.Project.Application.app_name(igniter)
      device_module = Igniter.Project.Module.module_name(igniter, "Device")
      config_module = Igniter.Project.Module.module_name(igniter, "SootDeviceConfig")
      qemu_module = Igniter.Project.Module.module_name(igniter, "QEMU")
      health_module = Igniter.Project.Module.module_name(igniter, "Telemetry.SystemHealth")

      igniter
      |> Igniter.Project.Formatter.import_dep(:soot_device)
      |> create_config_module(config_module, app_name, device_module)
      |> create_device_module(device_module, health_module, options)
      |> maybe_create_health_module(health_module, options)
      |> maybe_add_os_mon(options)
      |> maybe_add_missing_targets(options)
      |> seed_application_config(app_name)
      |> add_supervisor_child(device_module, config_module)
      |> maybe_compose_gen_tests(options)
      |> bake_bootstrap_credentials(options)
      |> note_next_steps(app_name, device_module, qemu_module, options)
    end

    # `mix soot_device.gen.tests` does the heavy lifting of
    # scaffolding the test suite + `<App>.QEMU` helper + `rel/vm.args.eex`.
    # The default is on; `--no-tests` skips composition for operators
    # who want a bare install.
    #
    # `--example` flows through so the example-only telemetry test
    # lands alongside `<App>.Telemetry.SystemHealth`.
    defp maybe_compose_gen_tests(igniter, options) do
      if options[:tests] do
        argv =
          case options[:example] do
            true -> ["--example"]
            false -> ["--no-example"]
            _ -> []
          end

        Igniter.compose_task(igniter, "soot_device.gen.tests", argv)
      else
        igniter
      end
    end

    # `--bootstrap-cert`, `--bootstrap-key` and `--trust-pem` copy the
    # given PEMs into the project's `rootfs_overlay/etc/soot/` so
    # Nerves bakes them into the firmware, at the paths the generated
    # `identity` block reads.
    #
    # The certificate and key must be given together.
    defp bake_bootstrap_credentials(igniter, options) do
      cert = options[:bootstrap_cert]
      key = options[:bootstrap_key]

      igniter =
        case options[:trust_pem] do
          nil -> igniter
          trust -> bake_pem!(igniter, "rootfs_overlay/etc/soot/trust.pem", trust)
        end

      cond do
        cert && key ->
          igniter
          |> bake_pem!("rootfs_overlay/etc/soot/bootstrap.pem", cert)
          |> bake_pem!("rootfs_overlay/etc/soot/bootstrap.key", key)

        cert || key ->
          Igniter.add_warning(igniter, """
          --bootstrap-cert and --bootstrap-key must be passed together.
          Neither was baked into the rootfs_overlay. Provide both flags,
          or omit both and put the files on the device yourself.
          """)

        true ->
          igniter
      end
    end

    # A re-run (for instance to bake credentials into a project that
    # was generated without them) must not fail on the modules the
    # first run created: they are the operator's from then on.
    defp create_module_unless_exists(igniter, module, contents) do
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, module)

      if exists? do
        igniter
      else
        Igniter.Project.Module.create_module(igniter, module, contents)
      end
    end

    defp bake_pem!(igniter, target, source_path) do
      if !File.exists?(source_path) do
        Mix.raise("PEM file to bake into the firmware does not exist: #{source_path}")
      end

      contents = File.read!(source_path)

      if Igniter.exists?(igniter, target) do
        # Operator already has a baked cert/key. Don't overwrite.
        igniter
      else
        Igniter.create_new_file(igniter, target, contents)
      end
    end

    defp create_config_module(igniter, config_module, app_name, device_module) do
      create_module_unless_exists(
        igniter,
        config_module,
        """
        @moduledoc \"\"\"
        Reads the device-side configuration that the `SootDevice` DSL
        runtime uses at boot, and gates whether the device supervisor
        actually starts.

        The `SootDevice` `use` declaration takes `contract_url`,
        `enroll_url`, and `serial` at compile time. Production devices
        usually want runtime values; this helper exposes them as a
        keyword list passed to the device module's child_spec, where
        `SootDevice.Runtime` merges them over the compile-time values.

        ## Supervisor gating

        The device runtime opens storage, reads bootstrap PEMs, and
        contacts the backend on boot — none of which work on a
        developer host. `child_spec/1` here therefore skips the device
        child by default whenever `Mix.target() == :host` (the
        Nerves-idiomatic gate, captured at compile time). Override at
        runtime by setting `Application.put_env(:#{app_name},
        :start_device_supervisor, true_or_false)` before the
        application starts.

        Generated stub — adjust freely.
        \"\"\"

        @app :#{app_name}

        # `Mix.target/0` is a Mix-only function, so we have to capture
        # it at compile time — Mix isn't available inside a release.
        @start_default Mix.target() != :host

        @doc \"\"\"
        Returns a child spec the operator's application supervisor
        can drop in. When `:start_device_supervisor` (default
        `Mix.target() != :host`) is true, this delegates to
        `#{inspect(device_module)}.child_spec/1`. Otherwise it
        returns a no-op child whose `start_link/1` returns
        `:ignore`, so host `mix test` runs cleanly without booting
        the device runtime.
        \"\"\"
        @spec child_spec(term()) :: Supervisor.child_spec()
        def child_spec(_arg) do
          if start_supervisor?() do
            #{inspect(device_module)}.child_spec(device_opts())
          else
            %{
              id: __MODULE__,
              start: {__MODULE__, :start_link, [:noop]},
              type: :worker,
              restart: :temporary
            }
          end
        end

        @doc false
        @spec start_link(:noop) :: :ignore
        def start_link(:noop), do: :ignore

        @doc \"\"\"
        Returns `true` if the application supervisor should start the
        device runtime. Reads `Application.get_env(:#{app_name},
        :start_device_supervisor)` with a `Mix.target() != :host`
        compile-time default.
        \"\"\"
        @spec start_supervisor?() :: boolean()
        def start_supervisor? do
          Application.get_env(@app, :start_device_supervisor, @start_default)
        end

        @doc \"\"\"
        Builds the keyword list passed as `extra_opts` to
        `#{inspect(device_module)}.child_spec/1`.
        \"\"\"
        @spec device_opts(keyword()) :: keyword()
        def device_opts(overrides \\\\ []) do
          persistence_dir = fetch!(:persistence_dir)

          [
            serial: fetch!(:serial),
            contract_url: fetch!(:contract_url),
            enroll_url: fetch!(:enroll_url),
            storage: storage_binding(persistence_dir),
            enrollment_token: fetch!(:enrollment_token),
            mqtt: mqtt_opts(),
            mobius: [persistence_dir: Path.join(persistence_dir, "mobius")]
          ]
          |> Keyword.merge(overrides)
        end

        # With `:mqtt` true (or a `:mqtt_host`) the device connects to
        # the broker the contract bundle names, as itself: its device
        # id as client id, its tenant id as username, its operational
        # certificate. `:mqtt_host` / `:mqtt_port` override the bundle's
        # address. Otherwise MQTT (and with it shadow, commands and
        # actions) is left out.
        defp mqtt_opts do
          host = fetch!(:mqtt_host)

          if fetch!(:mqtt) or host do
            port = fetch!(:mqtt_port)
            port = if is_binary(port), do: String.to_integer(port), else: port
            [transport_opts: Enum.reject([host: host, port: port], &is_nil(elem(&1, 1)))]
          else
            false
          end
        end

        @doc "Fetches a single config key, raising if unset."
        @spec fetch!(atom()) :: term()
        def fetch!(key) do
          case Application.fetch_env(@app, key) do
            {:ok, value} -> value
            :error -> raise "missing " <> inspect(@app) <> " config key " <> inspect(key)
          end
        end

        defp storage_binding(dir) do
          case fetch!(:operational_storage) do
            :memory -> SootDeviceProtocol.Storage.Memory.open!()
            :file_system -> SootDeviceProtocol.Storage.Local.open!(dir)
          end
        end
        """
      )
    end

    defp create_device_module(igniter, device_module, health_module, options) do
      create_module_unless_exists(
        igniter,
        device_module,
        device_module_body(health_module, options)
      )
    end

    defp device_module_body(health_module, options) do
      health_inspect = inspect(health_module)

      telemetry_body =
        if options[:example] do
          """
            # Batch streams: sampled into Mobius, one row per `resolution`
            # window, uploaded every `every`. A value is only sent for a
            # window in which it was sampled.
            stream :cpu do
              report :batch, every: {5, :minute}, resolution: {1, :minute}
              metric :load_1m, :last_value
              metric :load_5m, :last_value
              metric :load_15m, :last_value
              metric :user_pct, :last_value
              metric :system_pct, :last_value
              metric :iowait_pct, :last_value
              sample interval: {10, :second}, source: &#{health_inspect}.cpu_sample/0
            end

            stream :memory do
              report :batch, every: {5, :minute}, resolution: {1, :minute}
              metric :total_bytes, :last_value
              metric :used_bytes, :last_value
              metric :available_bytes, :last_value
              metric :cached_bytes, :last_value
              metric :swap_total_bytes, :last_value
              metric :swap_used_bytes, :last_value
              sample interval: {30, :second}, source: &#{health_inspect}.memory_sample/0
            end

            stream :disk do
              report :batch, every: {15, :minute}, resolution: {5, :minute}
              constant :mount_point, "/"
              metric :total_bytes, :last_value
              metric :used_bytes, :last_value
              metric :available_bytes, :last_value
              sample interval: {1, :minute}, source: &#{health_inspect}.disk_sample/0
            end

            # An immediate stream: each row goes out when it is reported
            # (see report_weather/3 below), and is retried from a small
            # in-memory outbox if that fails.
            stream :outdoor_temperature do
              report :immediate
              metric :celsius, :last_value
              metric :humidity_pct, :last_value
            end
          """
        else
          """
            # stream :environment do
            #   report :batch, every: {5, :minute}, resolution: {1, :minute}
            #   metric :temperature_c, :last_value
            #   sample interval: {1, :second}, source: &__MODULE__.read_environment/0
            # end
            #
            # stream :door do
            #   report :immediate
            # end
          """
        end

      example_functions =
        if options[:example] do
          """

          @doc \"\"\"
          Report an outdoor reading on the immediate
          `:outdoor_temperature` stream. Returns the row's sequence
          number.
          \"\"\"
          @spec report_weather(number(), number(), String.t()) ::
                  {:ok, non_neg_integer()} | {:error, term()}
          def report_weather(celsius, humidity_pct, sensor_id \\\\ "outdoor") do
            report(:outdoor_temperature, %{
              celsius: celsius,
              humidity_pct: humidity_pct,
              sensor_id: sensor_id
            })
          end
          """
        else
          ""
        end

      """
      @moduledoc \"\"\"
      Declarative device definition.

      The compile-time `contract_url` / `enroll_url` / `serial` are
      placeholders. The runtime values, and everything else that
      differs per device or environment (storage, enrollment token,
      MQTT broker), come from `<App>.SootDeviceConfig.device_opts/1`,
      which `SootDevice.Runtime` merges over what is declared here.

      What the device does, section by section:

        * `identity`: enrolls with the bootstrap certificate and keeps
          what it gets back: the operational certificate, its device
          id and its tenant id.
        * MQTT needs no section: the device connects to the broker the
          contract bundle names, with its device id as client id, its
          tenant id as username and that certificate. It is switched
          on with the `:mqtt` config key; without it `shadow` and
          `commands` do not run. Add `mqtt do host "..." end` only to
          override the bundle's broker.
        * `shadow`: applies desired state through `on_change` handlers
          and publishes the `report` values, on the topics and with
          the attributes the bundle's shadow declares.
        * `commands`: answers the backend's commands. A `handle` is
          matched by name to a command in the bundle, which says where
          it arrives and in which format it is answered; the backend
          has to declare `ping` (and a shadow with `identify`,
          `firmware_version` and `uptime_s`) for these to run.
        * Actions the backend serves are called with
          `call_action(:name, payload)`.
        * `telemetry`: streams named after streams the backend
          declares. `report :batch` binds schema fields to Mobius
          metrics and uploads one row per resolution window;
          `report :immediate` uploads each row passed to `report/2`.

      Mobius (the store for numeric data) and MobiusSmarts (health
      detection, see `health/0`) run with their defaults; add
      `mobius do … end` / `health do … end` to change them. See
      `SootDevice` for the full DSL.

      Generated by `mix soot_device.install`. This file is yours.
      \"\"\"

      use SootDevice,
        contract_url: "https://placeholder.invalid/.well-known/soot/contract",
        enroll_url: "https://placeholder.invalid/enroll",
        serial: "PLACEHOLDER-SERIAL"

      identity do
        bootstrap_cert_path "/etc/soot/bootstrap.pem"
        bootstrap_key_path "/etc/soot/bootstrap.key"
        # CA certificates the backend's (and broker's) TLS certificates
        # and the contract bundle's signature are checked against.
        trust_pem_path "/etc/soot/trust.pem"
        operational_storage :file_system
      end

      # Topics, QoS and payload formats of the shadow and the commands
      # come from the contract bundle; here are only the handlers.
      shadow do
        on_change :identify, &__MODULE__.handle_identify/2
        report :firmware_version, value: &__MODULE__.firmware_version/0
        report :uptime_s, value: &__MODULE__.uptime_s/0, every: {1, :minute}
      end

      commands do
        handle :ping, &__MODULE__.handle_ping/2
      end

      telemetry do
      #{telemetry_body}end

      @doc \"\"\"
      Shadow handler for the desired `identify` flag (blink an LED,
      sound a buzzer). Returning `:ok` accepts the value into the
      reported state; `{:error, reason}` refuses it.
      \"\"\"
      def handle_identify(value, _meta) when is_boolean(value), do: :ok
      def handle_identify(_value, _meta), do: {:error, :not_a_boolean}

      @doc \"\"\"
      Command handler: replies to `ping` with `pong`. The reply is
      encoded in the format the backend declares for the command.
      \"\"\"
      def handle_ping(_payload, _meta), do: {:reply, "pong"}

      @doc false
      def firmware_version do
        case Application.spec(Application.get_application(__MODULE__) || :kernel, :vsn) do
          nil -> "unknown"
          vsn -> to_string(vsn)
        end
      end

      @doc false
      def uptime_s, do: div(elem(:erlang.statistics(:wall_clock), 0), 1_000)
      #{example_functions}\
      """
    end

    defp maybe_create_health_module(igniter, health_module, options) do
      if options[:example] do
        create_module_unless_exists(
          igniter,
          health_module,
          health_module_body()
        )
      else
        igniter
      end
    end

    # Adapted from `NervesHubLink.Extensions.Health.MetricSet.{CPU,Memory,Disk}`.
    # Each sampler returns a map of measurements keyed by the field
    # names of the matching `:cpu` / `:memory` / `:disk` stream on the
    # backend (the defaults from `mix soot_telemetry.install`). The
    # stream's `sample` emits the map as a telemetry event and its
    # `metric` declarations record the values in Mobius. The operator
    # owns this file post-install and can swap in board-specific probes
    # without re-running the installer.
    defp health_module_body do
      ~S'''
      @moduledoc """
      Default device health metric collection — CPU load + utilization,
      memory, and disk usage. Generated by
      `mix soot_device.install --example`. Adapted from
      `NervesHubLink.Extensions.Health.MetricSet`. Operators own this
      file; tailor the samplers as your device behavior grows.

      The map keys returned by `cpu_sample/0`, `memory_sample/0`, and
      `disk_sample/0` match the field names of the matching default
      streams in `soot_telemetry` and the `metric` declarations in the
      device module's `telemetry` block. A sampler that cannot read its
      source returns `%{}`, and nothing is recorded for that tick.
      """

      @doc "CPU sample — load averages from /proc/loadavg + utilization from :cpu_sup."
      @spec cpu_sample() :: map()
      def cpu_sample do
        Map.merge(load_averages(), cpu_utilization())
      end

      @doc "Memory sample — parsed from /proc/meminfo on Linux."
      @spec memory_sample() :: map()
      def memory_sample do
        case File.read("/proc/meminfo") do
          {:ok, content} -> parse_meminfo(content)
          _ -> %{}
        end
      end

      @doc "Disk sample for the root mount, via :disksup.get_disk_data/0."
      @spec disk_sample() :: map()
      def disk_sample do
        ensure_os_mon_started()

        case find_root_mount() do
          {_mount, total_kb, capacity_pct} ->
            total_bytes = total_kb * 1024
            used_bytes = round(capacity_pct / 100 * total_bytes)

            # :disksup doesn't expose inode counts; the stream's
            # inode columns are left null.
            %{
              total_bytes: total_bytes,
              used_bytes: used_bytes,
              available_bytes: total_bytes - used_bytes
            }

          _ ->
            %{}
        end
      end

      defp load_averages do
        with {:ok, content} <- File.read("/proc/loadavg"),
             [m1, m5, m15, _, _] <- String.split(content, " "),
             {f1, _} <- Float.parse(m1),
             {f5, _} <- Float.parse(m5),
             {f15, _} <- Float.parse(m15) do
          %{load_1m: f1, load_5m: f5, load_15m: f15}
        else
          _ -> %{}
        end
      end

      defp cpu_utilization do
        ensure_os_mon_started()

        case :cpu_sup.util([:detailed]) do
          {:all, _busy_pct, _idle_pct, kw} when is_list(kw) ->
            %{
              user_pct: Keyword.get(kw, :user, 0.0) * 1.0,
              system_pct: Keyword.get(kw, :kernel, 0.0) * 1.0,
              iowait_pct: Keyword.get(kw, :wait, 0.0) * 1.0
            }

          _ ->
            %{}
        end
      rescue
        _ -> %{}
      end

      defp parse_meminfo(content) do
        kb_by_key =
          content
          |> String.split("\n", trim: true)
          |> Enum.reduce(%{}, fn line, acc ->
            with [key, value] <- String.split(line, ~r/:\s+/, parts: 2),
                 {kb, _} <- Integer.parse(value) do
              Map.put(acc, key, kb * 1024)
            else
              _ -> acc
            end
          end)

        total = Map.get(kb_by_key, "MemTotal", 0)
        available = Map.get(kb_by_key, "MemAvailable", 0)
        swap_total = Map.get(kb_by_key, "SwapTotal", 0)
        swap_free = Map.get(kb_by_key, "SwapFree", 0)

        %{
          total_bytes: total,
          available_bytes: available,
          used_bytes: max(total - available, 0),
          cached_bytes: Map.get(kb_by_key, "Cached", 0),
          swap_total_bytes: swap_total,
          swap_used_bytes: max(swap_total - swap_free, 0)
        }
      end

      defp find_root_mount do
        Enum.find(:disksup.get_disk_data(), fn {key, _, _} ->
          key in [~c"/", ~c"/root"]
        end)
      end

      defp ensure_os_mon_started do
        case Application.ensure_all_started(:os_mon) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
          _ -> :error
        end
      end
      '''
    end

    defp maybe_add_os_mon(igniter, options) do
      if options[:example] do
        Igniter.Project.MixProject.update(igniter, :application, [:extra_applications], fn
          nil ->
            {:ok, {:code, [:logger, :os_mon]}}

          zipper ->
            Igniter.Code.List.append_new_to_list(zipper, :os_mon)
        end)
      else
        igniter
      end
    end

    # `mix nerves.new` (nerves_bootstrap 1.14 and later) no longer
    # lists every official Nerves system: `rpi3a` was replaced by
    # `rpi0_2` in its default target list, although
    # `nerves_system_rpi3a` is still released with the other Raspberry
    # Pi systems and is the one that boots a Raspberry Pi 3 A+. A
    # multi-target project gets it back here.
    #
    # Not added: `osd32mp1` and `grisp2`. nerves_bootstrap 1.15.3
    # dropped them because their kernels are waiting for an update, and
    # their last releases pin an older toolchain and `nerves_system_br`
    # than the other systems do: with either of them in mix.exs,
    # `mix deps.get` fails to resolve.
    #
    # `{target, system dependency, version requirement}`.
    @extra_targets [{:rpi3a, :nerves_system_rpi3a, "~> 2.0"}]

    defp maybe_add_missing_targets(igniter, options) do
      if options[:targets] && Igniter.exists?(igniter, "mix.exs") do
        Igniter.update_elixir_file(igniter, "mix.exs", fn zipper ->
          {:ok, Enum.reduce(@extra_targets, zipper, &add_target/2)}
        end)
      else
        igniter
      end
    end

    # Only a project that already carries several targets and their
    # systems is extended. One generated with `--target` named its
    # targets on purpose, and a plain Mix project has neither.
    defp add_target({target, system, requirement}, zipper) do
      with {:ok, targets} <- all_targets(zipper),
           true <- length(targets) > 1,
           {:ok, _} <- first_system_dep(zipper) do
        zipper
        |> add_target_atom(target, targets)
        |> add_system_dep(target, system, requirement)
      else
        _ -> zipper
      end
    end

    defp add_target_atom(zipper, target, targets) do
      if target in targets do
        zipper
      else
        {:ok, list} = all_targets_list(zipper)

        list
        |> insert_sorted(target, &literal_atom/1, target)
        |> Sourceror.Zipper.top()
      end
    end

    defp add_system_dep(zipper, target, system, requirement) do
      {:ok, first} = first_system_dep(zipper)

      if has_system_dep?(first, system) do
        zipper
      else
        dep =
          Sourceror.parse_string!(
            ~s({#{inspect(system)}, #{inspect(requirement)}, runtime: false, targets: #{inspect(target)}})
          )

        # `first` is the first `nerves_system_*` entry; its parent is
        # the deps list.
        first
        |> Sourceror.Zipper.up()
        |> insert_sorted(system, &system_dep_name/1, dep)
        |> Sourceror.Zipper.top()
      end
    end

    # Inserts `quoted` into the list at `zipper`, in front of the first
    # item whose key (as `key_fun` reads it) sorts after `key`, or
    # behind the last item that has a key at all.
    defp insert_sorted(zipper, key, key_fun, quoted) do
      items = list_items(zipper)

      case Enum.find(items, &(key_fun.(&1) > key and key_fun.(&1) != nil)) do
        nil ->
          items
          |> Enum.reverse()
          |> Enum.find(&(key_fun.(&1) != nil))
          |> Sourceror.Zipper.insert_right(quoted)

        item ->
          Sourceror.Zipper.insert_left(item, quoted)
      end
    end

    defp list_items(zipper) do
      zipper
      |> Igniter.Code.Common.maybe_move_to_single_child_block()
      |> Sourceror.Zipper.down()
      |> Stream.iterate(&Sourceror.Zipper.right/1)
      |> Enum.take_while(&(&1 != nil))
    end

    defp all_targets_list(zipper) do
      with {:ok, zipper} <-
             Igniter.Code.Module.move_to_attribute_definition(zipper, :all_targets),
           zipper when zipper != nil <- Sourceror.Zipper.down(zipper),
           zipper when zipper != nil <- Sourceror.Zipper.down(zipper),
           true <- Igniter.Code.List.list?(zipper) do
        {:ok, zipper}
      else
        _ -> :error
      end
    end

    defp all_targets(zipper) do
      with {:ok, list} <- all_targets_list(zipper),
           targets = list |> list_items() |> Enum.map(&literal_atom/1),
           true <- Enum.all?(targets) do
        {:ok, targets}
      else
        _ -> :error
      end
    end

    defp first_system_dep(zipper) do
      Igniter.Code.Common.move_to(zipper, &(system_dep_name(&1) != nil))
    end

    defp has_system_dep?(first, system) do
      first
      |> Sourceror.Zipper.up()
      |> list_items()
      |> Enum.any?(&(system_dep_name(&1) == system))
    end

    # The name of a `{:nerves_system_*, ...}` dependency tuple, or nil.
    defp system_dep_name(zipper) do
      with true <- Igniter.Code.Tuple.tuple?(zipper),
           {:ok, name} <- Igniter.Code.Tuple.tuple_elem(zipper, 0),
           name when is_atom(name) and name != nil <- literal_atom(name),
           true <- name |> Atom.to_string() |> String.starts_with?("nerves_system_") do
        name
      else
        _ -> nil
      end
    end

    defp literal_atom(zipper) do
      case Sourceror.Zipper.node(zipper) do
        {:__block__, _, [atom]} when is_atom(atom) -> atom
        atom when is_atom(atom) -> atom
        _ -> nil
      end
    end

    defp seed_application_config(igniter, app_name) do
      env_prefix = app_name |> Atom.to_string() |> String.upcase()

      igniter
      |> set_config(app_name, :contract_url, """
      System.get_env("#{env_prefix}_CONTRACT_URL", "https://localhost:4000/.well-known/soot/contract")\
      """)
      |> set_config(app_name, :enroll_url, """
      System.get_env("#{env_prefix}_ENROLL_URL", "https://localhost:4000/enroll")\
      """)
      |> set_config(app_name, :enrollment_token, """
      System.get_env("SOOT_ENROLLMENT_TOKEN")\
      """)
      |> set_config(app_name, :mqtt, """
      System.get_env("#{env_prefix}_MQTT", "false") == "true"\
      """)
      |> set_config(app_name, :mqtt_host, """
      System.get_env("#{env_prefix}_MQTT_HOST")\
      """)
      |> set_config(app_name, :mqtt_port, """
      System.get_env("#{env_prefix}_MQTT_PORT")\
      """)
      |> set_config(app_name, :serial, """
      System.get_env("#{env_prefix}_SERIAL", "DEV-0000-000001")\
      """)
      |> set_config(app_name, :operational_storage, ":file_system")
      |> set_config(app_name, :persistence_dir, """
      System.get_env("#{env_prefix}_PERSISTENCE_DIR", "/data/soot")\
      """)
    end

    defp set_config(igniter, app_name, key, code_string) do
      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        app_name,
        [key],
        {:code, Sourceror.parse_string!(code_string)}
      )
    end

    # The supervisor child is `<App>.SootDeviceConfig`, not
    # `<App>.Device`. The config module's `child_spec/1` gates on
    # `Mix.target/0` (captured at compile time, with a runtime
    # override) so a host `mix test` does not boot the device
    # runtime — opening storage + reading bootstrap PEMs would crash
    # without a real device backing it. On Nerves targets the
    # wrapper delegates straight to `<App>.Device.child_spec/1`.
    defp add_supervisor_child(igniter, _device_module, config_module) do
      Igniter.Project.Application.add_new_child(igniter, config_module)
    end

    defp note_next_steps(igniter, app_name, device_module, qemu_module, options) do
      env_prefix = app_name |> Atom.to_string() |> String.upcase()

      baked =
        [
          {options[:bootstrap_cert] && options[:bootstrap_key], "bootstrap.pem"},
          {options[:bootstrap_cert] && options[:bootstrap_key], "bootstrap.key"},
          {options[:trust_pem], "trust.pem"}
        ]

      {present, missing} = Enum.split_with(baked, fn {given, _file} -> given end)

      bootstrap_lines =
        """

        The device reads its credentials from `/etc/soot/`:
        #{Enum.map_join(present, "", fn {_, file} -> "  * `#{file}` — baked in via `rootfs_overlay/etc/soot/#{file}`\n" end)}\
        #{Enum.map_join(missing, "", fn {_, file} -> "  * `#{file}` — NOT provided\n" end)}\
        """ <>
          if missing == [] do
            ""
          else
            """
            Re-run with `--bootstrap-cert <path> --bootstrap-key <path>
            --trust-pem <path>` to bake the missing files into the
            firmware, or provision them onto the device. Without the
            trust chain nothing connects: every server is verified.
            """
          end

      tests_lines =
        if options[:tests] do
          """
            * `test/#{app_name}/device_test.exs` — host-side tests; they
              boot the device against an in-process backend.
            * `test/#{app_name}/qemu_test.exs` — QEMU integration tests
              (tagged `:qemu`, skipped by default).
            * `test/support/qemu.ex` — `#{inspect(qemu_module)}`, the
              QEMU boot + RPC helper.
            * `rel/vm.args.eex` — distribution flags gated on
              `MIX_ENV=test`.
          """
        else
          ""
        end

      qemu_lines =
        if options[:tests] do
          """
            3. For QEMU integration tests:
                 MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware
                 mix test --include qemu
          """
        else
          """
            3. For QEMU integration tests, re-run with the default
               `--tests` (or `mix soot_device.gen.tests`) to scaffold
               the suite.
          """
        end

      Igniter.add_notice(igniter, """
      soot_device installed.

      Generated:
        * `lib/#{app_name}/device.ex` — the `SootDevice` DSL module:
          identity, a shadow handler and reports, a `ping` command and
          telemetry streams. Compile-time URLs are
          placeholders; the runtime values come from `:#{app_name}`
          Application env via `<App>.SootDeviceConfig.device_opts/1`.
        * `lib/#{app_name}/soot_device_config.ex` — config helper.
      #{tests_lines}  * `{#{inspect(device_module)}, ...}` is now in your application
          supervision tree.
        * `config/config.exs` seeded with placeholder
          `:#{app_name}, :contract_url` etc., env-overridable via
          `#{env_prefix}_CONTRACT_URL`, `#{env_prefix}_ENROLL_URL`,
          `#{env_prefix}_SERIAL`, `#{env_prefix}_MQTT`,
          `#{env_prefix}_MQTT_HOST`, `#{env_prefix}_MQTT_PORT`,
          `#{env_prefix}_PERSISTENCE_DIR`, and `SOOT_ENROLLMENT_TOKEN`.
      #{bootstrap_lines}
      Next steps:

        1. Set `#{env_prefix}_CONTRACT_URL` and friends to your Soot
           backend URLs and `SOOT_ENROLLMENT_TOKEN` to the device's
           enrollment token. For MQTT set `#{env_prefix}_MQTT=true` and
           add `{:emqtt, "~> 1.16"}` to your deps (the client is an
           optional dependency). The broker's address, the device's
           MQTT identity and every topic come from the backend;
           `#{env_prefix}_MQTT_HOST` / `_MQTT_PORT` only override the
           address.
        2. Boot the app on the target. The device supervisor starts
           Mobius, enrolls, fetches the contract, connects to the
           broker and uploads telemetry. Stream schemas and MQTT topics
           arrive with the contract bundle; nothing is uploaded before,
           nor before the clock is set. The shadow and the `ping`
           command run once the backend declares them.
      #{qemu_lines}\
      """)
    end
  end
else
  defmodule Mix.Tasks.SootDevice.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task `soot_device.install` requires igniter. Add
      `{:igniter, "~> 0.9"}` to your project deps and try again, or
      invoke via:

          mix igniter.install soot_device

      For more information, see https://hexdocs.pm/igniter
      """)

      exit({:shutdown, 1})
    end
  end
end
