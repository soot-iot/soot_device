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
        default: 900,
        doc:
          "Seconds between saves of the history to disk; `nil` saves on clean shutdown " <>
            "only. Every save rewrites the whole history file, so this is a trade between " <>
            "flash wear and what a power cut loses: the history recorded since the last " <>
            "save, of which only the part not yet uploaded matters (normally one upload " <>
            "interval of each batch stream, more during an outage). The default is 15 " <>
            "minutes, 96 writes a day."
      ],
      clock: [
        type: {:or, [:atom, {:in, [nil]}]},
        default: SootDeviceProtocol.Telemetry.Clock,
        doc:
          "A module with `synchronized?/0` (a `Mobius.Clock`) telling whether the wall " <>
            "clock is set. Mobius holds back the snapshots it takes before that (its last " <>
            "100) and re-stamps them with the real time afterwards, and telemetry is not " <>
            "uploaded until then. The default asks NervesTime when it is running and " <>
            "otherwise accepts any time later than the firmware build. `nil` means the " <>
            "clock is never checked by Mobius; data recorded before time sync is then " <>
            "dropped instead of uploaded with a wrong time."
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
