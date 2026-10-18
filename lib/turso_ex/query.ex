defmodule TursoEx.Query do
  @moduledoc false
  defstruct [:name, :statement, command: :query]
end

defimpl DBConnection.Query, for: TursoEx.Query do
  @text_datetime_format "%Y-%m-%d %H:%M:%S"

  def parse(query, _opts), do: query
  def describe(query, _opts), do: query

  def encode(_query, params, _opts) do
    datetime_type = Application.get_env(:turso_ex, :datetime_type, :iso8601)
    Enum.map(params, &encode_param(&1, datetime_type))
  end

  def decode(_query, result, _opts), do: result

  defp encode_param(%DateTime{} = value, datetime_type) do
    case DateTime.shift_zone(value, "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase) do
      {:ok, utc_datetime} ->
        encode_datetime(:utc, utc_datetime, datetime_type)

      {:error, reason} ->
        raise ArgumentError, "could not normalize DateTime query parameter: #{inspect(reason)}"
    end
  end

  defp encode_param(%NaiveDateTime{} = value, datetime_type) do
    encode_datetime(:naive, value, datetime_type)
  end

  defp encode_param(value, _datetime_type), do: value

  defp encode_datetime(kind, value, datetime_type) do
    if Code.ensure_loaded?(TursoEx.Ecto.Codec) do
      codec_function = if kind == :utc, do: :utc_datetime_encode, else: :naive_datetime_encode

      case apply(TursoEx.Ecto.Codec, codec_function, [value, datetime_type]) do
        {:ok, encoded} ->
          encoded

        :error ->
          raise ArgumentError, "could not encode #{kind} query parameter: #{inspect(value)}"
      end
    else
      encode_datetime_without_ecto(value, datetime_type)
    end
  end

  defp encode_datetime_without_ecto(%DateTime{} = value, :iso8601),
    do: DateTime.to_iso8601(value)

  defp encode_datetime_without_ecto(%DateTime{} = value, :text_datetime),
    do: Calendar.strftime(value, @text_datetime_format)

  defp encode_datetime_without_ecto(%NaiveDateTime{} = value, :iso8601),
    do: NaiveDateTime.to_iso8601(value)

  defp encode_datetime_without_ecto(%NaiveDateTime{} = value, :text_datetime),
    do: Calendar.strftime(value, @text_datetime_format)

  defp encode_datetime_without_ecto(_value, datetime_type) do
    raise ArgumentError,
          "expected datetime type to be either `:iso8601` or `:text_datetime`, but received #{inspect(datetime_type)}"
  end
end

defimpl String.Chars, for: TursoEx.Query do
  def to_string(%TursoEx.Query{statement: statement}) when is_binary(statement), do: statement
  def to_string(%TursoEx.Query{command: command}), do: "TursoEx #{command}"
end
