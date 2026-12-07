defmodule SootDevice.Extension do
  @moduledoc """
  Spark extension that contributes the `SootDevice` sections —
  `identity`, `mqtt`, `shadow`, `commands`, `topics`, `telemetry`,
  `mobius`, `health` —
  to a using module.

  This is wired up automatically via `use SootDevice, ...`; users do
  not need to reference the extension by hand.
  """

  alias SootDevice.Dsl

  @identity_section %Spark.Dsl.Section{
    name: :identity,
    describe: "Identity and persistent storage configuration.",
    schema: Dsl.Identity.schema()
  }

  use Spark.Dsl.Extension,
    sections: [
      @identity_section,
      Dsl.MQTT.section(),
      Dsl.Shadow.section(),
      Dsl.Commands.section(),
      Dsl.Topics.section(),
      Dsl.Telemetry.section(),
      Dsl.Mobius.section(),
      Dsl.Health.section()
    ],
    transformers: [SootDevice.Transformers.VerifyTelemetry, SootDevice.Transformers.VerifyHealth]
end
