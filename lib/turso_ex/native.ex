defmodule TursoEx.Native do
  @moduledoc false

  @on_load :load_nif

  def load_nif do
    case :code.priv_dir(:turso_ex) do
      dir when is_list(dir) ->
        nif_path = Path.join([List.to_string(dir), "native", "libturso_ex"])
        :erlang.load_nif(String.to_charlist(nif_path), 0)

      _ ->
        {:error, :priv_dir_unavailable}
    end
  end

  def open_local(_path), do: :erlang.nif_error(:nif_not_loaded)

  def open_sync(_path, _remote_url_or_nil, _auth_token_or_nil, _ca_bundle_pem_or_nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def connect(_database), do: :erlang.nif_error(:nif_not_loaded)

  def execute(connection, sql, params),
    do: execute(connection, sql, params, 15_000, :erlang.unique_integer([:positive, :monotonic]))

  def execute(connection, sql, params, timeout_ms),
    do:
      execute(
        connection,
        sql,
        params,
        timeout_ms,
        :erlang.unique_integer([:positive, :monotonic])
      )

  def execute(_connection, _sql, _params, _timeout_ms, _operation_id),
    do: :erlang.nif_error(:nif_not_loaded)

  def query_rows(connection, sql, params),
    do:
      query_rows(
        connection,
        sql,
        params,
        15_000,
        :erlang.unique_integer([:positive, :monotonic])
      )

  def query_rows(connection, sql, params, timeout_ms),
    do:
      query_rows(
        connection,
        sql,
        params,
        timeout_ms,
        :erlang.unique_integer([:positive, :monotonic])
      )

  def query_rows(_connection, _sql, _params, _timeout_ms, _operation_id),
    do: :erlang.nif_error(:nif_not_loaded)

  def open_cursor(_connection, _sql, _params, _timeout_ms, _operation_id),
    do: :erlang.nif_error(:nif_not_loaded)

  def fetch_cursor(cursor, max_rows, max_bytes),
    do: fetch_cursor(cursor, max_rows, max_bytes, 15_000)

  def fetch_cursor(_cursor, _max_rows, _max_bytes, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  def close_cursor(_cursor), do: :erlang.nif_error(:nif_not_loaded)
  def set_busy_timeout(_connection, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)
  def interrupt_connection(_connection, _operation_id), do: :erlang.nif_error(:nif_not_loaded)
  def acquire_migration_lock(_path, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)
  def release_migration_lock(_lock), do: :erlang.nif_error(:nif_not_loaded)
  def sync(_database, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)
  def update_token(_database, _auth_token), do: :erlang.nif_error(:nif_not_loaded)
  def close_connection(_connection), do: :erlang.nif_error(:nif_not_loaded)
  def close_database(_database), do: :erlang.nif_error(:nif_not_loaded)
end
