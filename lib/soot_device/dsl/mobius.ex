defmodule SootDevice.Dsl.Mobius do
  @moduledoc false

  alias SootDevice.Duration

  @section %Spark.Dsl.Section{
    name: :mobius,
    describe: """
    The Mobius instance that stores the device's numeric data: stream
    metrics, device self-metrics and anything else the application
    registers.
    """,
    schema: [
      start?: [
        type: :boolean,
        default: true,
        doc:
          "Start Mobius in the device's supervision tree. Set to `false` when the host " <>
            "application runs its own instance (named by `instance`) and registers the " <>
            "metrics from `SootDevice.Runtime.metrics/1` with it."
      ],
      instance: [type: :atom, default: :mobius, doc: "The Mobius instance name."],
      persistence_dir: [
        type: :string,
        default: "/data",
        doc: "Where Mobius saves its history (in a subdirectory named after the instance)."
      ],
      autosave_interval: [
        type: {:or, [:pos_integer, {:in, [nil]}]},
        default: 300,
        doc:
          "Seconds between saves of the history to disk; `nil` saves on clean shutdown " <>
            "only. History recorded since the last save is lost on power failure."
      ],
      clock: [
        type: :atom,
        doc:
          "A `Mobius.Clock` module (for example `NervesTime`). With one, Mobius holds " <>
            "back snapshots taken before the clock is set and re-stamps them once it is; " <>
            "without one they are recorded, and uploaded, with whatever time the device " <>
            "booted with."
      ],
      self_metrics?: [
        type: :boolean,
        default: true,
        doc: "Record the BEAM self-metrics (`SootDevice.SelfMetrics`)."
      ],
      self_metrics_interval: [type: Duration.type(), default: {10, :second}],
      metrics: [
        type: {:fun, 0},
        doc: "Returns extra `Telemetry.Metrics` definitions to register."
      ],
      seconds: [
        type: :pos_integer,
        doc:
          "Per-second snapshots kept. Default 120, or enough to cover two upload " <>
            "intervals of any batch stream with a sub-minute resolution (at most 3600)."
      ],
      minutes: [type: :pos_integer, doc: "Per-minute snapshots kept. Default 120."],
      hours: [type: :pos_integer, doc: "Hourly snapshots kept. Default 48."],
      days: [type: :pos_integer, doc: "Daily snapshots kept. Default 60."]
    ]
  }

  def section, do: @section
end
