defmodule TursoEx do
  @moduledoc """
  DBConnection entry point for the official Rust Turso engine.

  Data that must be synchronized later has to use Turso's sync engine from its
  first write. If the remote endpoint is not known yet, open with
  `sync_enabled: true` and no `:remote_url`; this uses deferred bootstrap and
  needs no token or network request for local SQL. After the endpoint is known,
  close every handle and reopen the same path with `sync_enabled: true` and the
  chosen `:remote_url`, then call `update_token/2` after authentication and
  `sync/1`. A plain local-only database opened without `sync_enabled: true` does
  not retroactively track prior writes for sync.

  Every managed DBConnection connection enables and verifies foreign-key
  enforcement. Direct calls to `TursoEx.Native` are low-level and retain the
  Turso engine default (`PRAGMA foreign_keys = OFF`); callers using that API
  must enable it themselves and must not concurrently open a managed database
  file.

  A physical database path has one active connection mode and remote endpoint
  in this BEAM application. Pools using the same path and configuration share
  one database handle. A different mode or endpoint is rejected until every
  handle is closed. For a file created with `sync_enabled: true` and no URL,
  reopen it with the selected `:remote_url` after all handles close. A plain
  local-only file is not guaranteed to sync-track earlier writes when opened
  later with `:remote_url`. Keep `sync_enabled: true` for every open of a
  sync-managed file; do not reopen it local-only.
  """

  alias TursoEx.{DatabaseOwner, Query, SyncDeadline}

  def start_link(opts) when is_list(opts) do
    {:ok, _started} = Application.ensure_all_started(:turso_ex)
    DBConnection.start_link(TursoEx.Connection, pool_opts(opts))
  end

  def child_spec(opts) when is_list(opts) do
    DBConnection.child_spec(TursoEx.Connection, pool_opts(opts))
  end

  def query(pool, sql, params \\ [], opts \\ []) do
    execute_query(pool, %Query{command: :query, statement: sql}, params, opts)
  end

  def execute(pool, sql, params \\ [], opts \\ []) do
    execute_query(pool, %Query{command: :execute, statement: sql}, params, opts)
  end

  @doc """
  Pull remote changes and push local changes for a sync-enabled database.

  The :sync_timeout option is the maximum Rust-side deadline in milliseconds
  for the combined native pull/push operation. It defaults to 30 seconds and is
  capped at five minutes. The caller's :timeout (15 seconds by default) and
  optional absolute monotonic :deadline are converted once at API entry and
  shared with DBConnection and the Rust operation. Rust stops early enough for
  DBConnection to return its timeout to the caller. With :timeout set to
  :infinity and no :deadline, only :sync_timeout applies.

  When the Rust deadline expires, its sync future is cancelled and DBConnection
  disconnects that checkout so the next call can retry on a fresh connection.
  """
  def sync(pool, opts \\ []) do
    connection_opts = SyncDeadline.connection_opts(opts, System.monotonic_time(:millisecond))

    case execute_query(pool, %Query{command: :sync}, [], connection_opts) do
      {:ok, _result} -> :ok
      {:error, _error} = error -> error
    end
  end

  def update_token(database_opts, token) when is_list(database_opts) and is_binary(token) do
    {:ok, _started} = Application.ensure_all_started(:turso_ex)

    DatabaseOwner.update_token(
      database_key(database_opts),
      Keyword.get(database_opts, :remote_url),
      token
    )
  end

  def database_key(opts) do
    case Keyword.fetch!(opts, :database) do
      path when path in [":memory:", :memory] ->
        {:memory, Keyword.get(opts, :remote_url)}

      path when is_binary(path) ->
        TursoEx.DatabasePath.normalize(path)

      path ->
        raise ArgumentError, ":database must be a path string or :memory:, got: #{inspect(path)}"
    end
  end

  # owner_key used to include remote_url and allowed two handles for one file.
  # Ignore legacy/custom values so all managed pools go through the path lock.
  defp pool_opts(opts), do: Keyword.delete(opts, :owner_key)

  defp execute_query(pool, query, params, opts) do
    connection_opts = SyncDeadline.connection_opts(opts, System.monotonic_time(:millisecond))

    case DBConnection.execute(pool, query, params, connection_opts) do
      {:ok, _query, result} -> {:ok, result}
      other -> other
    end
  end
end
