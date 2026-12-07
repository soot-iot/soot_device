defmodule SootDevice do
  @moduledoc """
  Declarative device definition on top of `soot_device_protocol`.

  A module that does `use SootDevice, contract_url: ..., enroll_url:
  ..., serial: ...` describes a device in seven sections:

    * `identity`  — bootstrap credentials and where state is persisted.
    * `mqtt`      — the broker shadow and commands run over.
    * `shadow`    — handlers for desired state, and reported values.
    * `commands`  — command handlers.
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

  ## Generated functions

  The using module gets `child_spec/1`, `child_specs/1` and
  `start_link/1` (see `SootDevice.Runtime` for the options), plus:

    * `report(stream, row)` — `SootDevice.report/3`.
    * `measure(stream, measurements)` — `SootDevice.measure/3`.
    * `health()` — `SootDevice.health/1`.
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

  alias SootDevice.{Info, Runtime, Sampler}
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
  `:degraded` or `:critical`, `:findings` lists the active conditions),
  or `{:error, :not_running}` when health detection is disabled or not
  started.

  Findings are also published as `[:mobius_smarts, :finding, ...]`
  telemetry events; delivering alerts is up to the application.
  """
  @spec health(module()) :: {:ok, map()} | {:error, :not_running}
  def health(device) do
    {:ok, MobiusSmarts.status(Runtime.name(device, :health))}
  rescue
    ArgumentError -> {:error, :not_running}
  end

  defp fetch_stream(device, name) do
    case Enum.find(Info.streams(device), &(&1.name == name)) do
      nil -> {:error, :unknown_stream}
      stream -> {:ok, stream}
    end
  end
end
