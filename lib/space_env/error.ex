defmodule SpaceEnv.Error do
  @moduledoc """
  A failed call: the platform's error answer (`{"error": {"code", "message", "retry"}}`), or
  `code: "unreachable"` when the socket could not be reached at all.

  `retry` is true when the same call may succeed later. Repeat reads and receives; check
  before repeating a call that changes something, which may already have taken effect.
  """

  defexception [:status, :code, :message, retry: false, body: nil]

  @type t :: %__MODULE__{
          status: non_neg_integer() | nil,
          code: String.t(),
          message: String.t(),
          retry: boolean(),
          body: term()
        }

  @doc false
  def from_response(status, %{"error" => %{} = e} = body) do
    %__MODULE__{
      status: status,
      code: e["code"] || "internal",
      message: e["message"] || "",
      retry: e["retry"] == true,
      body: body
    }
  end

  def from_response(status, body) do
    %__MODULE__{
      status: status,
      code: "http_#{status}",
      message: "unexpected answer (#{status})",
      retry: status in [502, 503, 504],
      body: body
    }
  end

  @doc false
  def unreachable(exception) do
    %__MODULE__{
      code: "unreachable",
      message: "cannot reach the space-env socket: #{Exception.message(exception)}",
      retry: true,
      body: exception
    }
  end

  @impl true
  def message(%__MODULE__{code: code, message: message}), do: "#{code}: #{message}"
end
