defmodule SootDevice.Runtime do
  @moduledoc """
  Turns a `SootDevice` module into a supervision tree.

  The tree is `:rest_for_one`, in this order:

      ├─ Mobius                       (unless `mobius do start? false end`)
      ├─ SootDeviceProtocol.Enrollment
      ├─ SootDeviceProtocol.MQTT.Client      (unless MQTT is off, see `:mqtt`)
      ├─ SootDeviceProtocol.Contract.Refresh
      ├─ SootDeviceProtocol.Shadow.Sync      (with MQTT and a `shadow` block)
      ├─ SootDeviceProtocol.Commands.Dispatcher  (with MQTT and `commands`)
      ├─ SootDeviceProtocol.Actions          (with MQTT)
      ├─ SootDeviceProtocol.Topics           (with MQTT)
      ├─ SootDeviceProtocol.Telemetry.Pipeline   (with `telemetry` streams)
      ├─ SootDevice.ShadowReporter    (for shadow `report` declarations)
      ├─ SootDevice.Sampler           (one per `sample`, one for self-metrics)
      └─ MobiusSmarts                 (unless `health do enabled? false end`; `SootDevice.Health`)

  The protocol components come from
  `SootDeviceProtocol.Supervisor.children/1`, which also hands every new
  contract bundle to the pipeline, the shadow, the command dispatcher,
  the action caller and the plain topics, and tells them when enrollment
  has completed. Contract refresh and telemetry upload wait for
  enrollment: the backend serves them to an operational certificate.

  ## MQTT

  The MQTT client connects as the enrolled device (client id = device
  id, username = tenant id, the operational certificate) to the broker
  the contract bundle names; the `mqtt` block and the `:mqtt` start
  option override the address. Shadow, commands, actions and plain
  topics take their topics from the bundle and the device's identity. So
  a device needs no MQTT configuration at all, only the `:emqtt`
  dependency (`{:emqtt, "~> 1.16"}` in the application's deps). Without
  it (and without a `:transport` of the caller's own) a device that
  declares no shadow, no commands, no topic handlers and no broker runs
  without MQTT. One that does cannot work, so it does not start:
  `child_specs/2` (and with it `start_link/2`) raises an `ArgumentError`
  that names the missing dependency. Either add it, or pass
  `mqtt: false` to run the device without MQTT on purpose.

  ## Options

  Options given to `child_spec/2` / `start_link/2` are merged over the
  `use SootDevice` options. Besides `:contract_url`, `:enroll_url` and
  `:serial`:

    * `:storage` — a `SootDeviceProtocol.Storage` binding, instead of
      the one the `identity` block describes.
    * `:trust_pems`, `:enrollment_token`, `:bootstrap_cert`,
      `:bootstrap_key` — the values themselves (PEM strings, a list of
      them for the trust chain), instead of reading them from the paths
      / environment variable in the `identity` block.

  A file the `identity` block points at that does not exist is logged
  and treated as absent rather than stopping the device: an enrolled
  device no longer needs its bootstrap credentials, and one that does
  keeps retrying enrollment.
    * `:mqtt` — a keyword merged over the client options built from
      the `mqtt` block (its `:transport_opts` are merged too), for
      values only known at runtime:
      `mqtt: [transport_opts: [host: System.fetch_env!("MQTT_HOST")]]`.
      `false` leaves MQTT out; shadow, commands, actions and topics
      are then not started (a warning says so if the device declares
      any).
    * `:mobius` — keyword merged over the `mobius` block (for example
      `[persistence_dir: ..., instance: ...]`).
    * `:health` — `false` to leave MobiusSmarts out.
    * `:metrics` — extra `Telemetry.Metrics` definitions.
    * `:http_client`, `:http_opts` — passed to every component that
      talks HTTP.
    * `:enrollment`, `:contract_refresh`, `:telemetry` — keywords merged
      over the generated options of that component.
    * `:auto_enroll`, `:auto_refresh`, `:contract_interval_ms` — passed
      to enrollment and contract refresh.
    * `:name` — the supervisor's name (default: the device module).
  """

  require Logger

  alias SootDevice.{Duration, Info, Sampler, SelfMetrics, ShadowReporter}
  alias SootDeviceProtocol.Storage
  alias Telemetry.Metrics

  @default_every {5, :minute}
  @default_resolution {1, :minute}
  @max_auto_seconds 3_600

  @spec child_spec(module(), keyword()) :: Supervisor.child_spec()
  def child_spec(device, extra_opts \\ []) do
    %{
      id: device,
      start: {__MODULE__, :start_link, [device, extra_opts]},
      type: :supervisor
    }
  end

  @spec start_link(module(), keyword()) :: Supervisor.on_start()
  def start_link(device, extra_opts \\ []) do
    children = child_specs(device, extra_opts)

    # Devices commonly hit transient network errors that take several
    # seconds to clear; the default 3-restarts-in-5-seconds is too
    # tight for that. Allow 5 in 60 — bounded enough to escalate a
    # truly broken device, generous enough to ride out a slow DHCP
    # lease.
    Supervisor.start_link(children,
      strategy: :rest_for_one,
      name: extra_opts[:name] || device,
      max_restarts: 5,
      max_seconds: 60
    )
  end

  @doc """
  The children `start_link/2` starts for `device`, in start order.
  Opens storage and reads the files the `identity` block points at.
  """
  @spec child_specs(module(), keyword()) :: [Supervisor.child_spec()]
  def child_specs(device, extra_opts \\ []) do
    opts = Keyword.merge(device.__soot_device_opts__(), extra_opts)
    serial = Keyword.fetch!(opts, :serial)
    identity = Info.identity(device)
    mobius = mobius_options(device, opts)

    trust_pems = read_trust_pems(identity, opts)
    mqtt = device |> mqtt_client_opts(opts, trust_pems) |> usable_mqtt(device, opts)

    ctx = %{
      device: device,
      opts: opts,
      serial: serial,
      identity: identity,
      storage: open_storage(identity, opts),
      trust_pems: trust_pems,
      mqtt: mqtt,
      mqtt?: is_list(mqtt),
      http: Keyword.take(opts, [:http_client, :http_opts]),
      mobius: mobius
    }

    Enum.concat([
      mobius_children(ctx),
      protocol_children(ctx),
      shadow_reporter_children(ctx),
      sampler_children(ctx),
      health_children(ctx)
    ])
  end

  @doc """
  The `Telemetry.Metrics` definitions the device needs registered with
  Mobius: one per stream `metric` (and, for a `:last_value` metric with
  a finite `max_age`, a counter of its reports, which is how a stale
  value is told from a fresh one), the self-metrics, a summary per
  health `watch`, and those returned by the `mobius` block's `metrics`
  function. A host that runs its own Mobius instance passes these to it.
  """
  @spec metrics(module(), keyword()) :: [Metrics.t()]
  def metrics(device, extra_opts \\ []) do
    mobius = mobius_options(device, extra_opts)

    stream_metrics =
      for stream <- Info.streams(device),
          metric <- stream.metrics,
          type <- metric_types(stream, metric) do
        tags = Keyword.keys(metric.tags)
        telemetry_metric(type, metric_name(stream, metric), tags: tags)
      end

    watch_metrics =
      for watch <- Info.health_watches(device) do
        Metrics.summary(watch.metric, tags: Keyword.keys(watch.tags))
      end

    self_metrics = if mobius[:self_metrics?], do: SelfMetrics.metrics(), else: []
    declared = if fun = mobius[:metrics], do: fun.(), else: []

    (stream_metrics ++
       watch_metrics ++ self_metrics ++ declared ++ Keyword.get(extra_opts, :metrics, []))
    |> Enum.uniq_by(&{&1.__struct__, &1.name, &1.tags})
  end

  # The report counter is only read by batch streams.
  defp metric_types(%{report: %{mode: :batch}}, %{type: :last_value, max_age: max_age})
       when max_age != :infinity,
       do: [:last_value, :counter]

  defp metric_types(_stream, metric), do: [metric.type]

  defp telemetry_metric(:last_value, name, opts), do: Metrics.last_value(name, opts)
  defp telemetry_metric(:counter, name, opts), do: Metrics.counter(name, opts)
  defp telemetry_metric(:sum, name, opts), do: Metrics.sum(name, opts)
  defp telemetry_metric(:summary, name, opts), do: Metrics.summary(name, opts)

  @doc """
  The MobiusSmarts configuration for `device`, or `nil` when health
  detection is off. It reads through `SootDevice.Health.Source`, which
  applies `health_tolerances/2`.
  """
  @spec health_config(SootDevice.Info.device(), keyword()) :: keyword() | nil
  def health_config(device, extra_opts \\ []) do
    health = Info.health_options(device)
    mobius = mobius_options(device, extra_opts)

    cond do
      not health[:enabled?] or Keyword.get(extra_opts, :health) == false ->
        nil

      health_watches(device, extra_opts) == [] ->
        nil

      true ->
        [
          watch: Enum.map(health_watches(device, extra_opts), &elem(&1, 0)),
          mobius_instance: mobius[:instance],
          source: SootDevice.Health.Source,
          resolution: health[:resolution],
          false_alarm_every: health[:false_alarm_every],
          novelty: health[:novelty]
        ]
        |> put_present(:trend_resolution, health[:trend_resolution])
        |> Keyword.merge(health[:options])
    end
  end

  @doc """
  The tolerance of each watched metric that has one, as
  `%{{metric, tags} => tolerance}`: those of the watched self-metrics
  (`SootDevice.SelfMetrics.tolerances/0`) and of each `watch` that
  declares one.
  """
  @spec health_tolerances(SootDevice.Info.device(), keyword()) :: %{
          optional({String.t(), map()}) => SootDevice.Health.tolerance()
        }
  def health_tolerances(device, extra_opts \\ []) do
    for {entry, tolerance} <- health_watches(device, extra_opts), tolerance != nil, into: %{} do
      case entry do
        name when is_binary(name) -> {{name, %{}}, tolerance}
        entry -> {{entry[:metric], entry[:tags]}, tolerance}
      end
    end
  end

  # `{MobiusSmarts watch entry, tolerance | nil}` pairs: the watched
  # self-metrics, then the declared watches. A declared watch of a
  # self-metric replaces the default entry.
  defp health_watches(device, extra_opts) do
    health = Info.health_options(device)
    mobius = mobius_options(device, extra_opts)

    declared =
      for watch <- Info.health_watches(device) do
        entry =
          [metric: watch.metric, tags: Map.new(watch.tags), histogram: watch.histogram]
          |> put_present(:ceiling, watch.ceiling)
          |> put_present(:floor, watch.floor)

        {entry, watch.tolerance}
      end

    redeclared = for {entry, _tolerance} <- declared, entry[:tags] == %{}, do: entry[:metric]

    self_watches =
      if health[:watch_self_metrics?] and mobius[:self_metrics?] do
        tolerances = SelfMetrics.tolerances()
        for name <- SelfMetrics.watched(), name not in redeclared, do: {name, tolerances[name]}
      else
        []
      end

    self_watches ++ declared
  end

  @doc "The process name of one of `device`'s components."
  @spec name(module(), atom()) :: atom()
  def name(device, component), do: Module.concat([device, "Runtime", pascal(component)])

  @doc "The Mobius metric name bound to a stream's `metric` declaration."
  @spec metric_name(SootDevice.Dsl.Telemetry.Stream.t(), SootDevice.Dsl.Telemetry.Metric.t()) ::
          String.t()
  def metric_name(_stream, %{name: name}) when is_binary(name), do: name
  def metric_name(stream, metric), do: "soot.#{stream.name}.#{metric.field}"

  @doc "The telemetry event a stream's sampler and `report/2` emit."
  @spec stream_event(SootDevice.Dsl.Telemetry.Stream.t()) :: [atom()]
  def stream_event(%{sample: %{event: [_ | _] = event}}), do: event
  def stream_event(stream), do: [:soot, stream.name]

  # ─── Mobius ─────────────────────────────────────────────────────────

  defp mobius_options(device, opts) do
    Keyword.merge(Info.mobius_options(device), Keyword.get(opts, :mobius, []))
  end

  defp mobius_children(%{mobius: mobius} = ctx) do
    if mobius[:start?] do
      args =
        [
          mobius_instance: mobius[:instance],
          metrics: metrics(ctx.device, ctx.opts),
          persistence_dir: mobius[:persistence_dir],
          database: Mobius.RRD.new(rrd_options(ctx.device, mobius))
        ]
        |> put_present(:autosave_interval, mobius[:autosave_interval])
        |> put_present(:clock, mobius[:clock])

      [Supervisor.child_spec({Mobius, args}, id: Mobius)]
    else
      []
    end
  end

  # Mobius keeps 120 per-second snapshots by default. A batch stream
  # with a sub-minute resolution needs the per-second tier to reach back
  # at least to its previous upload, so widen it to two upload intervals.
  defp rrd_options(device, mobius) do
    needed =
      for %{report: %{mode: :batch} = report} <- Info.streams(device),
          Duration.to_ms(report.resolution || @default_resolution) < 60_000 do
        div(Duration.to_ms(report.every || @default_every), 1_000) * 2
      end

    auto =
      if needed == [],
        do: [],
        else: [seconds: needed |> Enum.max() |> max(120) |> min(@max_auto_seconds)]

    auto
    |> Keyword.merge(
      Enum.reject(Keyword.take(mobius, [:seconds, :minutes, :hours, :days]), &is_nil(elem(&1, 1)))
    )
  end

  # ─── protocol components ────────────────────────────────────────────

  defp protocol_children(ctx) do
    [
      storage: ctx.storage,
      enrollment: enrollment_opts(ctx),
      mqtt: mqtt_opts(ctx),
      contract_refresh: contract_opts(ctx),
      shadow: shadow_opts(ctx),
      commands: commands_opts(ctx),
      actions: actions_opts(ctx),
      topics: topics_opts(ctx),
      telemetry: telemetry_opts(ctx)
    ]
    |> SootDeviceProtocol.Supervisor.children()
    |> Enum.map(fn {mod, opts} -> Supervisor.child_spec({mod, opts}, id: mod) end)
  end

  defp enrollment_opts(ctx) do
    [
      enroll_url: Keyword.fetch!(ctx.opts, :enroll_url),
      enrollment_token: lookup_enrollment_token(ctx.identity, ctx.opts),
      bootstrap_cert: pem(ctx.opts, :bootstrap_cert, ctx.identity[:bootstrap_cert_path]),
      bootstrap_key: pem(ctx.opts, :bootstrap_key, ctx.identity[:bootstrap_key_path]),
      trust_pems: ctx.trust_pems,
      auto_enroll: Keyword.get(ctx.opts, :auto_enroll, true),
      name: name(ctx.device, :enrollment)
    ]
    |> Keyword.merge(ctx.http)
    |> Keyword.merge(Keyword.get(ctx.opts, :enrollment, []))
  end

  defp mqtt_opts(%{mqtt?: false}), do: nil
  defp mqtt_opts(ctx), do: Keyword.put_new(ctx.mqtt, :name, name(ctx.device, :mqtt))

  # Client options from the `mqtt` block, with the `:mqtt` start option
  # merged over them. `nil` when MQTT is switched off. Host, port and
  # TLS are only passed on when declared: what is left out comes from
  # the contract bundle.
  defp mqtt_client_opts(device, opts, trust_pems) do
    declared = Info.mqtt_options(device)

    transport_opts =
      [keepalive: declared[:keepalive], trust_pems: mqtt_trust_pems(declared, trust_pems)]
      |> put_present(:host, declared[:host])
      |> put_present(:port, declared[:port])
      |> Keyword.merge(if is_boolean(declared[:tls]), do: [tls: declared[:tls]], else: [])

    case Keyword.get(opts, :mqtt) do
      false ->
        nil

      given when is_list(given) ->
        Keyword.merge([transport_opts: transport_opts], given, fn
          :transport_opts, base, override -> Keyword.merge(base, override)
          _key, _base, override -> override
        end)

      nil ->
        [transport_opts: transport_opts]
    end
  end

  # The default transport needs the optional :emqtt dependency. A
  # transport of the caller's own (the test transport) does not. Without
  # either, a device that asks for nothing over MQTT runs without it,
  # and one that does is not started: it would sit there disconnected,
  # with every handler it declares dead.
  defp usable_mqtt(nil, _device, _opts), do: nil

  defp usable_mqtt(mqtt, device, opts) do
    cond do
      Keyword.has_key?(mqtt, :transport) or Code.ensure_loaded?(:emqtt) ->
        mqtt

      wants = wants_mqtt(device, opts) ->
        raise ArgumentError, """
        #{inspect(device)} needs MQTT (it #{wants}) but the :emqtt client is not available.

        Add it to the deps of the application that runs the device, in mix.exs:

            {:emqtt, "~> 1.16"}

        then `mix deps.get`. (:emqtt is an optional dependency of \
        soot_device_protocol, so it is not pulled in by itself.)

        To run this device without MQTT instead, start it with `mqtt: false`; \
        to use another client, pass `mqtt: [transport: YourTransport]`.
        """

      true ->
        nil
    end
  end

  # Why the device needs MQTT, in words, or nil.
  defp wants_mqtt(device, opts) do
    cond do
      Info.shadow_handlers(device) != %{} or Info.shadow_reports(device) != [] ->
        "declares a shadow"

      Info.commands(device) != [] ->
        "declares commands"

      Info.topic_handlers(device) != [] ->
        "declares topic handlers"

      is_binary(Info.mqtt_options(device)[:host]) ->
        "names a broker in its mqtt block"

      is_list(Keyword.get(opts, :mqtt)) ->
        "is started with :mqtt options"

      true ->
        nil
    end
  end

  defp mqtt_trust_pems(declared, trust_pems) do
    case declared[:trust_pem_path] do
      nil -> trust_pems
      path -> List.wrap(read_optional_file(path))
    end
  end

  defp contract_opts(ctx) do
    [
      url: Keyword.fetch!(ctx.opts, :contract_url),
      trust_pems: ctx.trust_pems,
      interval_ms: Keyword.get(ctx.opts, :contract_interval_ms, 300_000),
      auto_refresh: Keyword.get(ctx.opts, :auto_refresh, true),
      name: name(ctx.device, :contract)
    ]
    |> Keyword.merge(ctx.http)
    |> Keyword.merge(Keyword.get(ctx.opts, :contract_refresh, []))
  end

  defp shadow_opts(ctx) do
    handlers = Info.shadow_handlers(ctx.device)
    reports = Info.shadow_reports(ctx.device)

    cond do
      handlers == %{} and reports == [] ->
        nil

      not ctx.mqtt? ->
        warn_no_mqtt(ctx, "shadow")
        nil

      true ->
        # Topics, QoS, retain and the attribute lists come from the
        # contract bundle.
        [
          mqtt_client: name(ctx.device, :mqtt),
          handlers: handlers,
          name: name(ctx.device, :shadow)
        ]
        |> put_present(:resource, Info.shadow_options(ctx.device)[:resource])
    end
  end

  defp commands_opts(ctx) do
    commands = Info.commands(ctx.device)

    cond do
      commands == [] ->
        nil

      not ctx.mqtt? ->
        warn_no_mqtt(ctx, "commands")
        nil

      true ->
        # Matched by name to the commands of the contract bundle, which
        # says where each arrives and how it is answered.
        [
          mqtt_client: name(ctx.device, :mqtt),
          handlers: Map.new(commands, &{Atom.to_string(&1.name), &1.handler}),
          name: name(ctx.device, :commands)
        ]
    end
  end

  # The backend's actions are in the contract bundle; nothing to declare.
  defp actions_opts(%{mqtt?: false}), do: nil

  defp actions_opts(ctx),
    do: [mqtt_client: name(ctx.device, :mqtt), name: name(ctx.device, :actions)]

  # Publishing by name needs no declaration; handlers are matched by
  # name to the topics of the contract bundle.
  defp topics_opts(%{mqtt?: false} = ctx) do
    if Info.topic_handlers(ctx.device) != [], do: warn_no_mqtt(ctx, "topic handlers")
    nil
  end

  defp topics_opts(ctx) do
    [
      mqtt_client: name(ctx.device, :mqtt),
      handlers: Map.new(Info.topic_handlers(ctx.device), &{Atom.to_string(&1.name), &1.handler}),
      name: name(ctx.device, :topics)
    ]
  end

  defp warn_no_mqtt(ctx, what) do
    Logger.warning(
      "#{inspect(ctx.device)} declares #{what} but MQTT is switched off " <>
        "(the :mqtt start option is false); #{what} will not run"
    )
  end

  defp telemetry_opts(ctx) do
    case Info.streams(ctx.device) do
      [] ->
        nil

      streams ->
        options = Info.telemetry_options(ctx.device)

        [
          base_url:
            options[:base_url] || derive_base_url(Keyword.fetch!(ctx.opts, :contract_url)),
          mobius: ctx.mobius[:instance],
          # With a clock, Mobius re-stamps what it recorded before the
          # time was known; without one those windows are dropped.
          pre_sync: if(ctx.mobius[:start?] and ctx.mobius[:clock], do: :keep, else: :drop),
          trust_pems: ctx.trust_pems,
          streams: Enum.map(streams, &stream_config(&1, ctx.serial)),
          outbox_rows: options[:outbox_rows],
          outbox_bytes: options[:outbox_bytes],
          max_batch_rows: options[:max_batch_rows],
          name: name(ctx.device, :telemetry)
        ]
        |> Keyword.merge(ctx.http)
        |> Keyword.merge(Keyword.get(ctx.opts, :telemetry, []))
    end
  end

  @doc false
  def stream_config(stream, serial) do
    report = stream.report

    # Offered for a `device_id` column; the pipeline leaves it out when
    # the schema has no such column or marks it server_set (the backend
    # then fills it from the client certificate).
    static =
      Map.new(stream.constants, &{Atom.to_string(&1.field), &1.value})
      |> Map.put_new("device_id", serial)

    config =
      %{mode: report.mode, static: static}
      |> put_present(:ingest_endpoint, stream.ingest_endpoint)
      |> put_present(:timestamp_field, stream.timestamp_field)

    config =
      case report.mode do
        :immediate ->
          config

        :batch ->
          Map.merge(config, %{
            interval_ms: Duration.to_ms(report.every || @default_every),
            resolution_s: div(Duration.to_ms(report.resolution || @default_resolution), 1_000),
            metrics: Enum.map(stream.metrics, &binding(stream, &1))
          })
      end

    {Atom.to_string(stream.name), config}
  end

  defp binding(stream, metric) do
    type = if metric.type == :summary, do: {:summary, metric.stat}, else: metric.type

    %{
      field: Atom.to_string(metric.field),
      metric: metric_name(stream, metric),
      type: type,
      tags: Map.new(metric.tags),
      max_age_s: max_age_s(metric.max_age)
    }
  end

  defp max_age_s(nil), do: nil
  defp max_age_s(:infinity), do: :infinity
  defp max_age_s(duration), do: div(Duration.to_ms(duration), 1_000)

  # ─── samplers, shadow reports, health ───────────────────────────────

  defp shadow_reporter_children(ctx) do
    reports = Info.shadow_reports(ctx.device)

    if reports != [] and ctx.mqtt? do
      reports =
        Enum.map(reports, fn r ->
          %{key: r.key, value: r.value, every: r.every && Duration.to_ms(r.every)}
        end)

      opts = [
        shadow: name(ctx.device, :shadow),
        reports: reports,
        name: name(ctx.device, :shadow_reporter)
      ]

      [Supervisor.child_spec({ShadowReporter, opts}, id: ShadowReporter)]
    else
      []
    end
  end

  defp sampler_children(ctx) do
    stream_samplers =
      for %{sample: %{} = sample} = stream <- Info.streams(ctx.device) do
        opts =
          [
            event: stream_event(stream),
            source: sample.source,
            interval: Duration.to_ms(sample.interval),
            stream: Atom.to_string(stream.name)
          ]
          |> put_present(
            :report_to,
            stream.report.mode == :immediate && name(ctx.device, :telemetry)
          )

        Supervisor.child_spec({Sampler, opts}, id: {Sampler, stream.name})
      end

    self_sampler =
      if ctx.mobius[:self_metrics?] do
        opts = [
          event: SelfMetrics.event(),
          source: &SelfMetrics.measure/0,
          interval: Duration.to_ms(ctx.mobius[:self_metrics_interval])
        ]

        [Supervisor.child_spec({Sampler, opts}, id: {Sampler, SelfMetrics})]
      else
        []
      end

    stream_samplers ++ self_sampler
  end

  defp health_children(ctx) do
    case health_config(ctx.device, ctx.opts) do
      nil ->
        []

      config ->
        [
          Supervisor.child_spec(
            {SootDevice.Health,
             name: name(ctx.device, :health),
             config: config,
             tolerances: health_tolerances(ctx.device, ctx.opts)},
            id: MobiusSmarts
          )
        ]
    end
  end

  # ─── helpers ────────────────────────────────────────────────────────

  defp put_present(collection, _key, value) when value in [nil, false], do: collection

  defp put_present(collection, key, value) when is_list(collection),
    do: Keyword.put(collection, key, value)

  defp put_present(collection, key, value) when is_map(collection),
    do: Map.put(collection, key, value)

  defp open_storage(identity, opts) do
    case Keyword.get(opts, :storage) do
      nil ->
        case identity[:operational_storage] do
          :memory -> Storage.Memory.open!()
          :file_system -> Storage.Local.open!(identity[:storage_dir])
        end

      binding ->
        binding
    end
  end

  defp read_trust_pems(identity, opts) do
    case Keyword.get(opts, :trust_pems) do
      nil ->
        List.wrap(read_optional_file(identity[:trust_pem_path]))

      pems when is_list(pems) ->
        pems
    end
  end

  defp pem(opts, key, path), do: Keyword.get(opts, key) || read_optional_file(path)

  defp read_optional_file(nil), do: nil

  defp read_optional_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} ->
        contents

      {:error, reason} ->
        Logger.warning("soot_device: cannot read #{path}: #{:file.format_error(reason)}")
        nil
    end
  end

  defp lookup_enrollment_token(identity, opts) do
    case Keyword.get(opts, :enrollment_token) do
      nil ->
        case identity[:enrollment_token_env] do
          nil -> nil
          var -> System.get_env(var)
        end

      token ->
        token
    end
  end

  defp derive_base_url(contract_url) do
    uri = URI.parse(contract_url)
    "#{uri.scheme}://#{uri.host}#{port_segment(uri.port)}"
  end

  defp port_segment(nil), do: ""
  defp port_segment(80), do: ""
  defp port_segment(443), do: ""
  defp port_segment(p), do: ":#{p}"

  defp pascal(:mqtt), do: "MQTT"
  defp pascal(component), do: component |> Atom.to_string() |> Macro.camelize()
end
