defmodule SootDevice do
  @moduledoc """
  Declarative device definition on top of `soot_device_protocol`.

  A module that does `use SootDevice, contract_url: ..., enroll_url:
  ..., serial: ...` describes a device in eight sections:

    * `identity`  — bootstrap credentials and where state is persisted.
    * `mqtt`      — overrides for the MQTT connection shadow, commands,
      actions and topics run over.
    * `shadow`    — handlers for desired state, and reported values.
    * `commands`  — handlers for the commands the backend sends.
    * `topics`    — handlers for the plain topics the backend declares.
    * `telemetry` — the streams the device feeds, and for each whether
      it is batched or reported immediately.
    * `mobius`    — the Mobius instance holding the device's numeric
      data.
    * `health`    — MobiusSmarts health detection.

  ## Example

      defmodule MyDevice do
        use SootDevice,
          contract_url: "https://soot.example.com/.well-known/soot/contract",
          enroll_url: "https://soot.example.com/enroll",
          serial: "ACME-EU-WIDGET-0001-000001"

        identity do
          bootstrap_cert_path "/etc/soot/bootstrap.pem"
          bootstrap_key_path "/etc/soot/bootstrap.key"
          trust_pem_path "/etc/soot/trust.pem"
        end

        telemetry do
          stream :environment do
            report :batch, every: {5, :minute}, resolution: {1, :minute}
            metric :temperature_c, :last_value
            metric :humidity, :last_value
            sample interval: {1, :second}, source: &MyDevice.read_environment/0
          end

          stream :door do
            report :immediate
            metric :opened, :counter, "door.opened.count"
          end
        end

        def read_environment, do: %{temperature_c: 21.4, humidity: 40.2}
      end

  In the host application:

      Supervisor.start_link([MyDevice], strategy: :one_for_one)

  and, wherever the door switch is handled:

      :telemetry.execute([:door, :opened], %{count: 1})
      MyDevice.report(:door, %{open: true})

  ## Telemetry: what is batched and what is immediate

  Mobius is the device's store for numeric data. Values reach it as
  `:telemetry` events: from a stream's `sample`, from `report/2`, or
  from the application's own `:telemetry.execute/3` calls. Each `metric`
  in a stream registers a Mobius metric and binds it to a schema field.

  A **batch** stream uploads one row per `resolution` window of Mobius
  history every `every`. Nothing else is buffered: after an outage the
  backlog is whatever Mobius still holds (see
  `SootDeviceProtocol.Telemetry.Pipeline`).

  An **immediate** stream uploads each row passed to `report/2` (or
  returned by its `sample`) at once, retrying from a small in-memory
  outbox. Its metrics still land in Mobius.

  A `:last_value` metric only yields a value while it is being
  reported: `max_age:` (default: the stream's resolution) is how long a
  report stays valid. After that the field is null, or the row is not
  sent if the schema requires the field.

  Fields the schema marks `server_set` are never sent. A `device_id`
  field that is not server-set gets the device serial. Other fixed
  columns are set with `constant`.

  Nothing is uploaded until the clock is synchronised; see the `mobius`
  block's `clock` option for what happens to data recorded before.

  ## MQTT: identity and topics come from the backend

  At enrollment the backend tells the device who it is (a device id and
  a tenant id) and the contract bundle tells it the rest: where the
  broker is, the topic, QoS and payload format of every command, action
  and shadow. The device connects with its device id as MQTT client id,
  its tenant id as username and its operational certificate, and fills
  the `:tenant_id` / `:device_id` placeholders of the bundle's topics
  with its own ids. None of this is declared in the device module:

      shadow do
        on_change :led, &MyDevice.set_led/2
        report :uptime_s, value: &MyDevice.uptime_s/0, every: {1, :minute}
      end

      commands do
        handle :reboot, &MyDevice.reboot/2
      end

  A `handle` is matched by name to a command in the bundle; shadow keys
  are checked against the attributes the bundle declares. What the
  bundle does not declare has no topic and does not run (a warning names
  each handler that is left without a command). When the backend
  publishes a new bundle the subscriptions follow it.

  The backend's actions need no declaration either:

      {:ok, config} = MyDevice.call_action(:claim_config, %{slot: 1})

  Nor do the plain topics the backend declares (`topic ..., as: :name`):
  a device publishes on those declared outbound and subscribes to those
  declared inbound, by name, with the declared QoS, retain flag and
  payload format. A name the bundle does not list is refused.

      topics do
        on_message :notices, &MyDevice.notice/2
      end

      :ok = MyDevice.publish(:events, %{door: "open"})
      :ok = MyDevice.subscribe(:announcements, fn payload, _meta -> ... end)

  The MQTT client (`:emqtt`) comes with `soot_device_protocol`; a device
  connects to the broker without further setup. Start it with
  `mqtt: false` to run without MQTT on purpose.

  ## Generated functions

  The using module gets `child_spec/1`, `child_specs/1` and
  `start_link/1` (see `SootDevice.Runtime` for the options), plus:

    * `report(stream, row)` — `SootDevice.report/3`.
    * `measure(stream, measurements)` — `SootDevice.measure/3`.
    * `health()` — `SootDevice.health/1`.
    * `call_action(name, payload \\\\ %{}, opts \\\\ [])` —
      `SootDevice.call_action/4`.
    * `publish(topic, payload, opts \\\\ [])`, `subscribe(topic, handler)`,
      `unsubscribe(topic)` — `SootDevice.publish/4`,
      `SootDevice.subscribe/3`, `SootDevice.unsubscribe/2`.
    * `mqtt_connected?()` — `SootDevice.mqtt_connected?/1`.
    * `shadow()` — `SootDevice.shadow/1`.
  """

  use Spark.Dsl,
    default_extensions: [extensions: [SootDevice.Extension]],
    opt_schema: [
      contract_url: [type: :string, required: true, doc: "URL of the contract bundle endpoint."],
      enroll_url: [type: :string, required: true, doc: "URL of the enrollment endpoint."],
      serial: [
        type: :string,
        required: true,
        doc: "Stable serial number identifying this device."
      ]
    ]

  @impl Spark.Dsl
  def handle_opts(opts) do
    quote do
      unquote(runtime_functions(opts))
      unquote(mqtt_functions())
    end
  end

  defp runtime_functions(opts) do
    quote bind_quoted: [opts: opts] do
      @soot_device_opts opts

      def __soot_device_opts__, do: @soot_device_opts

      def child_spec(extra_opts \\ []) do
        SootDevice.Runtime.child_spec(__MODULE__, extra_opts)
      end

      def child_specs(extra_opts \\ []) do
        SootDevice.Runtime.child_specs(__MODULE__, extra_opts)
      end

      def start_link(extra_opts \\ []) do
        SootDevice.Runtime.start_link(__MODULE__, extra_opts)
      end

      @doc "Report a row on one of this device's immediate streams. See `SootDevice.report/3`."
      def report(stream, row), do: SootDevice.report(__MODULE__, stream, row)

      @doc "Emit measurements for one of this device's streams. See `SootDevice.measure/3`."
      def measure(stream, measurements), do: SootDevice.measure(__MODULE__, stream, measurements)

      @doc "This device's health status. See `SootDevice.health/1`."
      def health, do: SootDevice.health(__MODULE__)

      defoverridable child_spec: 1, child_specs: 1, start_link: 1
    end
  end

  defp mqtt_functions do
    quote do
      @doc "Call an action the backend serves over MQTT. See `SootDevice.call_action/4`."
      def call_action(name, payload \\ %{}, opts \\ []),
        do: SootDevice.call_action(__MODULE__, name, payload, opts)

      @doc "Publish on a plain topic of the contract bundle. See `SootDevice.publish/4`."
      def publish(topic, payload, opts \\ []),
        do: SootDevice.publish(__MODULE__, topic, payload, opts)

      @doc "Subscribe to a plain topic of the contract bundle. See `SootDevice.subscribe/3`."
      def subscribe(topic, handler), do: SootDevice.subscribe(__MODULE__, topic, handler)

      @doc "Drop a topic subscription. See `SootDevice.unsubscribe/2`."
      def unsubscribe(topic), do: SootDevice.unsubscribe(__MODULE__, topic)

      @doc "Whether this device is connected to the broker. See `SootDevice.mqtt_connected?/1`."
      def mqtt_connected?, do: SootDevice.mqtt_connected?(__MODULE__)

      @doc "The shadow state this device has reported. See `SootDevice.shadow/1`."
      def shadow, do: SootDevice.shadow(__MODULE__)
    end
  end

  alias SootDevice.{Info, Runtime, Sampler}
  alias SootDeviceProtocol.{Actions, Topics}
  alias SootDeviceProtocol.Telemetry.Pipeline

  @doc """
  Emit `measurements` (a map keyed by field name) as `stream`'s
  telemetry event, so every `metric` of the stream that uses the default
  name is updated in Mobius. Non-numeric values are left out.

  This is what a stream's `sample` does with each sample; call it
  directly when the application takes the measurement itself.
  """
  @spec measure(module(), atom(), map()) :: :ok | {:error, :unknown_stream}
  def measure(device, stream, measurements) when is_atom(stream) and is_map(measurements) do
    with {:ok, stream} <- fetch_stream(device, stream) do
      Sampler.emit(Runtime.stream_event(stream), measurements, %{
        stream: Atom.to_string(stream.name)
      })
    end
  end

  @doc """
  Report `row` on an immediate stream: it is uploaded at once (and kept
  in the outbox for retry if that fails), and its numeric values are
  emitted as with `measure/3`. Returns the row's sequence number.

  Rows for a batch stream are not reported; emit telemetry events (or
  call `measure/3`) and let the stream's metrics collect them.
  """
  @spec report(module(), atom(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def report(device, stream, row) when is_atom(stream) and is_map(row) do
    case fetch_stream(device, stream) do
      {:ok, %{report: %{mode: :immediate}} = declared} ->
        Sampler.emit(Runtime.stream_event(declared), row, %{stream: Atom.to_string(stream)})
        Pipeline.report(Runtime.name(device, :telemetry), stream, row)

      {:ok, _batch} ->
        {:error, :batch_stream}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  The device's health as MobiusSmarts sees it: `{:ok, status}` with the
  map `MobiusSmarts.status/1` returns (`:level` is `:ok`, `:watch`,
  `:degraded` or `:critical`, `:findings` lists the active conditions,
  `:metrics` says for each watched metric whether detection is running),
  or `{:error, :not_running}` when health detection is disabled or not
  started.

  Each entry of `:metrics` also carries an `:explanation` sentence.
  `SootDevice.Health` describes the fields, how long learning takes and
  what a restart costs.

  Findings are also published as `[:mobius_smarts, :finding, ...]`
  telemetry events; delivering alerts is up to the application.
  """
  @spec health(module()) :: {:ok, map()} | {:error, :not_running}
  def health(device) do
    status = MobiusSmarts.status(Runtime.name(device, :health))
    resolution = Keyword.fetch!(Runtime.health_config(device), :resolution)

    {:ok, SootDevice.Health.explain(status, MobiusSmarts.Config.seconds(resolution))}
  rescue
    ArgumentError -> {:error, :not_running}
  end

  @doc """
  Call the action `name` that the backend serves over MQTT, as listed in
  the contract bundle's `actions.json`
  (`SootDeviceProtocol.Actions.call/4`).

  `payload` is encoded in the action's declared format (a map for `json`
  and `cbor`). For an action with a reply this waits for it, up to the
  action's declared timeout (`timeout:` in `opts` overrides it), and
  returns `{:ok, result}`; an action without a reply returns `:ok` once
  the broker has the request.

  Errors: `{:error, :unknown_action}` (the bundle lists no such action,
  or has not arrived yet), `{:error, :not_enrolled}`,
  `{:error, :not_connected}`, `{:error, :timeout}`,
  `{:error, {:action_failed, error}}` with the backend's error map, and
  `{:error, :not_running}` when the device runs without MQTT.
  """
  @spec call_action(module(), atom() | String.t(), term(), keyword()) ::
          :ok | {:ok, term()} | {:error, term()}
  def call_action(device, name, payload \\ %{}, opts \\ []) do
    Actions.call(Runtime.name(device, :actions), name, payload, opts)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  @doc """
  Publish `payload` on the plain topic the backend declared `as: name`
  (the contract bundle's `topics.json`;
  `SootDeviceProtocol.Topics.publish/4`). The topic must be declared
  `:outbound` or `:bidirectional`; its pattern is filled with the
  device's identity, and the payload is encoded and sent with the
  declared format, QoS and retain flag. `topic:` in `opts` gives the
  concrete topic for a pattern with a wildcard.

  Errors: `{:error, :unknown_topic}` (the bundle lists no such name, or
  has not arrived yet), `{:error, {:not_publishable, :inbound}}`,
  `{:error, :not_enrolled}`, `{:error, :not_connected}` (nothing is
  queued), `{:error, {:invalid_payload, detail}}`, and
  `{:error, :not_running}` when the device runs without MQTT.
  """
  @spec publish(module(), atom() | String.t(), term(), keyword()) :: :ok | {:error, term()}
  def publish(device, name, payload, opts \\ []) do
    Topics.publish(Runtime.name(device, :topics), name, payload, opts)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  @doc """
  Subscribe `handler` (`(payload, meta) -> any`) to the plain topic the
  backend declared `as: name`, which must be `:inbound` or
  `:bidirectional` (`SootDeviceProtocol.Topics.subscribe/3`). The name
  is checked against the bundle now, so before the first bundle has
  arrived this is `{:error, :unknown_topic}`; a handler declared in the
  `topics` block waits for the bundle instead.
  """
  @spec subscribe(module(), atom() | String.t(), (term(), map() -> any())) ::
          :ok | {:error, term()}
  def subscribe(device, name, handler) when is_function(handler, 2) do
    Topics.subscribe(Runtime.name(device, :topics), name, handler)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  @doc "Drop the handler and subscription of the plain topic `name`."
  @spec unsubscribe(module(), atom() | String.t()) :: :ok | {:error, :not_running}
  def unsubscribe(device, name) do
    Topics.unsubscribe(Runtime.name(device, :topics), name)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  @doc """
  Whether the device's MQTT client is connected to the broker. `false`
  as well when the device runs without MQTT or is not started.
  """
  @spec mqtt_connected?(module()) :: boolean()
  def mqtt_connected?(device) do
    SootDeviceProtocol.MQTT.Client.connected?(Runtime.name(device, :mqtt))
  catch
    :exit, _ -> false
  end

  @doc """
  The device's reported shadow state as it stands on the device: the
  values of the `report` declarations and the desired values its
  `on_change` handlers accepted, by attribute name. What the backend
  holds is the same once the device has been connected.
  `{:error, :not_running}` when the device runs without MQTT or
  declares no shadow.
  """
  @spec shadow(module()) :: {:ok, map()} | {:error, :not_running}
  def shadow(device) do
    {:ok, SootDeviceProtocol.Shadow.Sync.current(Runtime.name(device, :shadow))}
  catch
    :exit, _ -> {:error, :not_running}
  end

  defp fetch_stream(device, name) do
    case Enum.find(Info.streams(device), &(&1.name == name)) do
      nil -> {:error, :unknown_stream}
      stream -> {:ok, stream}
    end
  end
end
