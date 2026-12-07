defmodule SootDevice.Test.Backend do
  @moduledoc false
  # A plug standing in for the Soot backend: serves a signed contract
  # bundle and hands ingest requests to SootDeviceProtocol.Test.Ingest.

  @behaviour Plug
  import Plug.Conn

  alias SootDeviceProtocol.Test.Ingest

  @contract_path "/.well-known/soot/contract"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET", request_path: @contract_path} = conn, opts) do
    send_resp(conn, 200, bundle(opts).manifest_json)
  end

  def call(%Plug.Conn{method: "GET", request_path: @contract_path <> "/" <> rest} = conn, opts) do
    bundle = bundle(opts)
    [_fingerprint, path] = String.split(rest, "/", parts: 2)

    case Map.fetch(bundle.assets, path) do
      {:ok, body} -> send_resp(conn, 200, body)
      :error -> send_resp(conn, 404, "")
    end
  end

  def call(%Plug.Conn{method: "POST", request_path: "/ingest/" <> _} = conn, opts) do
    Ingest.call(conn, Ingest.init(agent: Keyword.fetch!(opts, :ingest)))
  end

  def call(conn, _opts), do: send_resp(conn, 404, "")

  defp bundle(opts), do: Agent.get(Keyword.fetch!(opts, :bundle), & &1)
end
