defmodule SootDevice.Info do
  @moduledoc """
  Introspection helpers for modules that `use SootDevice`.

      SootDevice.Info.identity(MyDevice)
      SootDevice.Info.mqtt_options(MyDevice)
      SootDevice.Info.shadow_handlers(MyDevice)
      SootDevice.Info.commands(MyDevice)
      SootDevice.Info.topic_handlers(MyDevice)
      SootDevice.Info.streams(MyDevice)
      SootDevice.Info.mobius_options(MyDevice)
      SootDevice.Info.health_options(MyDevice)
  """

  use Spark.InfoGenerator,
    extension: SootDevice.Extension,
    sections: [:identity, :mqtt, :shadow, :commands, :topics, :telemetry, :mobius, :health]

  alias SootDevice.Dsl

  @typedoc "A device module, or its DSL state while it is being compiled."
  @type device :: module() | map()

  @doc "All `on_change` declarations as a `%{key => handler}` map."
  @spec shadow_handlers(device()) :: %{required(atom()) => term()}
  def shadow_handlers(device) do
    device
    |> Spark.Dsl.Extension.get_entities([:shadow])
    |> Enum.filter(&match?(%Dsl.Shadow.OnChange{}, &1))
    |> Map.new(fn %{key: key, handler: handler} -> {key, handler} end)
  end

  @doc "All `report` declarations."
  @spec shadow_reports(device()) :: [Dsl.Shadow.Report.t()]
  def shadow_reports(device) do
    device
    |> Spark.Dsl.Extension.get_entities([:shadow])
    |> Enum.filter(&match?(%Dsl.Shadow.Report{}, &1))
  end

  @doc "Every command handler registered in the `commands do …` block."
  @spec commands(device()) :: [Dsl.Commands.Handle.t()]
  def commands(device) do
    Spark.Dsl.Extension.get_entities(device, [:commands])
  end

  @doc "Every `on_message` handler registered in the `topics do …` block."
  @spec topic_handlers(device()) :: [Dsl.Topics.OnMessage.t()]
  def topic_handlers(device) do
    Spark.Dsl.Extension.get_entities(device, [:topics])
  end

  @doc "Every stream registered in the `telemetry do …` block."
  @spec streams(device()) :: [Dsl.Telemetry.Stream.t()]
  def streams(device) do
    Spark.Dsl.Extension.get_entities(device, [:telemetry])
  end

  @doc "Identity options as a flat keyword list."
  @spec identity(device()) :: keyword()
  def identity(device) do
    [
      bootstrap_cert_path: get(device, :identity, :bootstrap_cert_path),
      bootstrap_key_path: get(device, :identity, :bootstrap_key_path),
      operational_storage: get(device, :identity, :operational_storage, :file_system),
      storage_dir: get(device, :identity, :storage_dir, "/data/soot"),
      enrollment_token_env:
        get(device, :identity, :enrollment_token_env, "SOOT_ENROLLMENT_TOKEN"),
      trust_pem_path: get(device, :identity, :trust_pem_path)
    ]
  end

  @doc """
  MQTT section options. `:host`, `:port` and `:tls` are `nil` when the
  block leaves them to the contract bundle.
  """
  @spec mqtt_options(device()) :: keyword()
  def mqtt_options(device) do
    [
      host: get(device, :mqtt, :host),
      port: get(device, :mqtt, :port),
      trust_pem_path: get(device, :mqtt, :trust_pem_path),
      keepalive: get(device, :mqtt, :keepalive, 60),
      tls: get_nilable(device, :mqtt, :tls, nil)
    ]
  end

  @doc "Shadow section options (`:resource`, the shadow declaration to use)."
  @spec shadow_options(device()) :: keyword()
  def shadow_options(device) do
    [resource: get(device, :shadow, :resource)]
  end

  @doc "Telemetry section options."
  @spec telemetry_options(device()) :: keyword()
  def telemetry_options(device) do
    [
      base_url: get(device, :telemetry, :base_url),
      outbox_rows: get(device, :telemetry, :outbox_rows, 1_000),
      outbox_bytes: get(device, :telemetry, :outbox_bytes, 1024 * 1024),
      max_batch_rows: get(device, :telemetry, :max_batch_rows, 1_000)
    ]
  end

  @doc "Mobius section options."
  @spec mobius_options(device()) :: keyword()
  def mobius_options(device) do
    [
      start?: get(device, :mobius, :start?, true),
      instance: get(device, :mobius, :instance, :mobius),
      persistence_dir: get(device, :mobius, :persistence_dir, "/data"),
      autosave_interval: get_nilable(device, :mobius, :autosave_interval, 900),
      clock: get_nilable(device, :mobius, :clock, SootDeviceProtocol.Telemetry.Clock),
      self_metrics?: get(device, :mobius, :self_metrics?, true),
      self_metrics_interval: get(device, :mobius, :self_metrics_interval, {10, :second}),
      metrics: get(device, :mobius, :metrics),
      seconds: get(device, :mobius, :seconds),
      minutes: get(device, :mobius, :minutes),
      hours: get(device, :mobius, :hours),
      days: get(device, :mobius, :days)
    ]
  end

  @doc "Health section options."
  @spec health_options(device()) :: keyword()
  def health_options(device) do
    [
      enabled?: get(device, :health, :enabled?, true),
      watch_self_metrics?: get(device, :health, :watch_self_metrics?, true),
      resolution: get(device, :health, :resolution, {1, :minute}),
      false_alarm_every: get(device, :health, :false_alarm_every, {1, :week}),
      trend_resolution: get(device, :health, :trend_resolution),
      novelty: get(device, :health, :novelty, false),
      options: get(device, :health, :options, [])
    ]
  end

  @doc "Every `watch` declared in the `health do …` block."
  @spec health_watches(device()) :: [Dsl.Health.Watch.t()]
  def health_watches(device) do
    Spark.Dsl.Extension.get_entities(device, [:health])
  end

  # An option whose value may legitimately be nil or false.
  defp get_nilable(device, section, name, default) do
    case Spark.Dsl.Extension.fetch_opt(device, [section], name) do
      {:ok, value} -> value
      :error -> default
    end
  end

  defp get(device, section, name, default \\ nil) do
    case Spark.Dsl.Extension.fetch_opt(device, [section], name) do
      {:ok, nil} -> default
      {:ok, value} -> value
      :error -> default
    end
  end
end
