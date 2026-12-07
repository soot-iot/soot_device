defmodule SootDevice.Dsl.MQTT do
  @moduledoc false

  @section %Spark.Dsl.Section{
    name: :mqtt,
    describe: """
    The MQTT connection shadow, commands and actions run over.

    The device connects as itself: MQTT 5, the operational certificate
    it got at enrollment, its device id as client id and its tenant id
    as username. None of that is configurable; the broker checks the
    pair against the certificate.

    Where it connects comes from the contract bundle (`broker.json`).
    The options here override the bundle, each on its own, and are what
    is used when the bundle names no broker. The device verifies the
    broker's certificate chain and host name, reconnects with backoff,
    and picks up a renewed certificate or a broker the bundle moved.
    """,
    schema: [
      host: [
        type: :string,
        doc:
          "Broker host name or IP address, instead of the bundle's. The broker's " <>
            "certificate must be issued for it."
      ],
      port: [
        type: :pos_integer,
        doc: "Broker port, instead of the bundle's (8883, or 1883 without TLS)."
      ],
      trust_pem_path: [
        type: :string,
        doc:
          "PEM file with the CA certificates the broker's chain must lead to. " <>
            "Defaults to the `identity` block's `trust_pem_path`. The CA certificates of " <>
            "the contract bundle's trust chain are trusted as well."
      ],
      keepalive: [
        type: :pos_integer,
        default: 60,
        doc: "Keepalive interval in seconds."
      ],
      tls: [
        type: :boolean,
        doc:
          "Instead of the bundle's setting (TLS unless it says otherwise). `false` " <>
            "connects without TLS and without a client certificate; only for a broker " <>
            "on a trusted local link, such as a development machine."
      ]
    ]
  }

  def section, do: @section
end
