defmodule TursoEx.Query do
  @moduledoc false
  defstruct [:name, :statement, command: :query]
end

defimpl DBConnection.Query, for: TursoEx.Query do
  def parse(query, _opts), do: query
  def describe(query, _opts), do: query
  def encode(_query, params, _opts), do: params
  def decode(_query, result, _opts), do: result
end

defimpl String.Chars, for: TursoEx.Query do
  def to_string(%TursoEx.Query{statement: statement}) when is_binary(statement), do: statement
  def to_string(%TursoEx.Query{command: command}), do: "TursoEx #{command}"
end
