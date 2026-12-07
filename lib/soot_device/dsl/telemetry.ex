defmodule SootDevice.Dsl.Telemetry do
  @moduledoc false

  alias SootDevice.Duration

  defmodule Report do
    @moduledoc false
    defstruct [:mode, :every, :resolution, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  defmodule Metric do
    @moduledoc false
    defstruct [:field, :type, :name, :stat, :tags, :max_age, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  defmodule Constant do
    @moduledoc false
    defstruct [:field, :value, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  defmodule Sample do
    @moduledoc false
    defstruct [:interval, :source, :event, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  defmodule Stream do
    @moduledoc false
    defstruct [
      :name,
      :report,
      :sample,
      :ingest_endpoint,
      :timestamp_field,
      metrics: [],
      constants: [],
      __spark_metadata__: nil
    ]

    @type t :: %__MODULE__{}
  end

  @report %Spark.Dsl.Entity{
    name: :report,
    describe: """
    How the stream reaches the backend. `:batch` uploads one row per
    `resolution` window of Mobius history every `every`; `:immediate`
    uploads each row as it is reported.
    """,
    target: Report,
    args: [:mode],
    schema: [
      mode: [type: {:in, [:batch, :immediate]}, required: true],
      every: [
        type: Duration.type(),
        doc: "Batch streams: how often a batch is uploaded. Default `{5, :minute}`."
      ],
      resolution: [
        type: Duration.type(),
        doc:
          "Batch streams: the width of the window each row covers, in whole seconds. " <>
            "Default `{1, :minute}`."
      ]
    ]
  }

  @metric %Spark.Dsl.Entity{
    name: :metric,
    describe: """
    Binds a schema field to a Mobius metric. The metric is registered
    with Mobius; a batch stream reads the field's value from its
    history.
    """,
    target: Metric,
    args: [:field, :type, {:optional, :name}],
    schema: [
      field: [type: :atom, required: true, doc: "The stream schema field."],
      type: [
        type: {:in, [:last_value, :counter, :sum, :summary]},
        required: true,
        doc:
          "`:last_value` is the most recent value reported, as long as it is no older " <>
            "than `max_age`; `:counter` and `:sum` the increase over the window; " <>
            "`:summary` a statistic of the observations in it."
      ],
      max_age: [
        type: {:or, [Duration.type(), {:in, [:infinity]}]},
        doc:
          "`:last_value` metrics: how long a reported value stays valid. A window whose " <>
            "end is further than this from the last report gets no value for the field: " <>
            "null if the schema allows it, otherwise the row is not sent. Defaults to the " <>
            "stream's `resolution`, so a row only carries values reported during its own " <>
            "window. `:infinity` repeats the last value for ever, which is right for " <>
            "state that is set once and holds, and wrong for a sensor."
      ],
      name: [
        type: :string,
        doc:
          "The `Telemetry.Metrics` name, e.g. `\"sensor.environment.temperature_c\"` for " <>
            "measurement `:temperature_c` of event `[:sensor, :environment]`. Defaults to " <>
            "`\"soot.<stream>.<field>\"`, which is what the stream's `sample` and " <>
            "`report/2` emit."
      ],
      stat: [
        type: {:in, [:average, :std_dev, :reports]},
        default: :average,
        doc: "Which statistic of a `:summary` metric the field holds."
      ],
      tags: [
        type: :keyword_list,
        default: [],
        doc: "Tag values identifying the series, taken from the event metadata."
      ]
    ]
  }

  @constant %Spark.Dsl.Entity{
    name: :constant,
    describe: "A fixed value sent in `field` of every row.",
    target: Constant,
    args: [:field, :value],
    schema: [
      field: [type: :atom, required: true],
      value: [type: :any, required: true]
    ]
  }

  @sample %Spark.Dsl.Entity{
    name: :sample,
    describe: """
    Calls `source` every `interval` and emits the map it returns as a
    telemetry event, which is how the values reach Mobius. On an
    immediate stream the map is also reported as a row.
    """,
    target: Sample,
    schema: [
      interval: [type: Duration.type(), required: true],
      source: [
        type: {:fun, 0},
        required: true,
        doc: "Returns a map of measurements keyed by field name."
      ],
      event: [
        type: {:list, :atom},
        doc: "The telemetry event to emit. Defaults to `[:soot, <stream>]`."
      ]
    ]
  }

  @stream %Spark.Dsl.Entity{
    name: :stream,
    describe: "A telemetry stream declared by the backend, and how this device feeds it.",
    target: Stream,
    args: [:name],
    entities: [report: [@report], metrics: [@metric], constants: [@constant], sample: [@sample]],
    singleton_entity_keys: [:report, :sample],
    schema: [
      name: [type: :atom, required: true],
      ingest_endpoint: [
        type: :string,
        doc: "Override the ingest path. Defaults to the one in the contract bundle."
      ],
      timestamp_field: [
        type: :atom,
        doc:
          "The field that receives the row time. Defaults to the schema's first " <>
            "device-side timestamp field."
      ]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :telemetry,
    describe: """
    Which telemetry streams the device feeds, and for each whether it is
    batched from Mobius history or reported immediately.
    """,
    schema: [
      base_url: [
        type: :string,
        doc:
          "Override the ingest base URL. Defaults to the host the contract bundle " <>
            "is fetched from."
      ],
      outbox_rows: [
        type: :pos_integer,
        default: 1_000,
        doc: "Immediate rows kept in memory while they cannot be uploaded."
      ],
      outbox_bytes: [type: :pos_integer, default: 1024 * 1024],
      max_batch_rows: [type: :pos_integer, default: 1_000, doc: "Rows per upload."]
    ],
    entities: [@stream]
  }

  def section, do: @section
end
