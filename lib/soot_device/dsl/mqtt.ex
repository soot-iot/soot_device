defmodule SootDevice.Dsl.MQTT do
  @moduledoc false

  @section %Spark.Dsl.Section{
    name: :mqtt,
    describe: """
    The MQTT broker the device connects to for shadow and commands. The
    device authenticates with the operational certificate it got at
    enrollment, verifies the broker's certificate chain and host name,
    reconnects with backoff, and picks up a renewed certificate. Without
    a `host` (here or in the `:mqtt` start option) there is no MQTT
    connection, and `shadow` and `commands` do not run.
    """,
    schema: [
      host: [
        type: :string,
        doc: "Broker host name or IP address. The broker's certificate must be issued for it."
      ],
      port: [type: :pos_integer, default: 8883],
      trust_pem_path: [
        type: :string,
        doc:
          "PEM file with the CA certificates the broker's chain must lead to. " <>
            "Defaults to the `identity` block's `trust_pem_path`."
      ],
      client_id: [
        type: :string,
        doc: "MQTT client id. Defaults to the device id assigned at enrollment."
      ],
      keepalive: [
        type: :pos_integer,
        default: 60,
        doc: "Keepalive interval in seconds."
      ],
      tls?: [
        type: :boolean,
        default: true,
        doc:
          "`false` connects without TLS and without a client certificate. Only for a " <>
            "broker on a trusted local link, such as a development machine."
      ]
    ]
  }

  def section, do: @section
end
