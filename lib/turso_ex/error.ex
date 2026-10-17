defmodule TursoEx.Error do
  @moduledoc "Error returned by the Turso engine and sync layer."
  defexception code: nil, message: "Turso engine error"

  def from_reason({code, message}) when is_atom(code) and is_binary(message),
    do: %__MODULE__{code: code, message: message}

  def from_reason(message) when is_binary(message), do: %__MODULE__{message: message}
  def from_reason(reason), do: %__MODULE__{message: inspect(reason)}
end
