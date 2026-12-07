defmodule SootDevice.Dsl.Health do
  @moduledoc false

  defmodule Watch do
    @moduledoc false
    defstruct [:metric, :ceiling, :floor, :histogram, :tags, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  @number {:or, [:integer, :float]}

  @watch %Spark.Dsl.Entity{
    name: :watch,
    describe: """
    A metric for MobiusSmarts to watch, in addition to the self-metrics.
    It is registered with Mobius as a summary metric.
    """,
    target: Watch,
    args: [:metric],
    schema: [
      metric: [type: :string, required: true, doc: "The `Telemetry.Metrics` name."],
      ceiling: [
        type: @number,
        doc: "The value at which the metric is a problem. Enables time-to-limit projections."
      ],
      floor: [type: @number],
      histogram: [type: :boolean, default: false],
      tags: [type: :keyword_list, default: []]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :health,
    describe: """
    On-device health detection with MobiusSmarts. By default it watches
    the BEAM self-metrics at one-minute resolution with a budget of one
    false alarm a week, and nothing else.
    """,
    schema: [
      enabled?: [type: :boolean, default: true, doc: "Start MobiusSmarts with the device."],
      watch_self_metrics?: [
        type: :boolean,
        default: true,
        doc: "Watch `SootDevice.SelfMetrics.watched/0`."
      ],
      resolution: [type: :any, default: {1, :minute}, doc: "The window width detectors work on."],
      false_alarm_every: [
        type: :any,
        default: {1, :week},
        doc: "How often a healthy device may raise a false alarm."
      ],
      trend_resolution: [
        type: :any,
        doc:
          "Window width for limit projections. Required when a `watch` sets a ceiling or floor."
      ],
      novelty: [
        type: {:in, [:auto, true, false]},
        default: false,
        doc: "Cross-metric novelty detection."
      ],
      options: [
        type: :keyword_list,
        default: [],
        doc: "Any other `MobiusSmarts.Config` keys."
      ]
    ],
    entities: [@watch]
  }

  def section, do: @section
end
