defmodule TursoEx.Connection do
  @moduledoc false
  use DBConnection

  alias TursoEx.{DatabaseOwner, Error, Native, Query, Result, SyncDeadline}

  @savepoint_prefix "turso_ex_sp_"
  @disconnect_codes [:io, :corrupt, :timeout]

  defstruct [:owner_key, :database, :connection, transaction_depth: 0]

  @impl DBConnection
  def connect(opts) do
    key = TursoEx.database_key(opts)
    busy_timeout_ms = Keyword.get(opts, :busy_timeout, 2_000)

    case DatabaseOwner.acquire(key, opts) do
      {:ok, database} ->
        connect_database(key, database, busy_timeout_ms)

      {:error, error} ->
        {:error, error}
    end
  end

  defp connect_database(key, database, busy_timeout_ms) do
    case Native.connect(database) do
      {:ok, connection} ->
        case configure_connection(connection, busy_timeout_ms) do
          :ok ->
            {:ok, %__MODULE__{owner_key: key, database: database, connection: connection}}

          {:error, error} ->
            Native.close_connection(connection)
            DatabaseOwner.release(key)
            {:error, error}
        end

      {:error, reason} ->
        DatabaseOwner.release(key)
        {:error, Error.from_reason(reason)}
    end
  end

  defp configure_connection(connection, busy_timeout_ms)
       when is_integer(busy_timeout_ms) and busy_timeout_ms >= 0 do
    with {:ok, :ok} <- Native.set_busy_timeout(connection, busy_timeout_ms),
         :ok <- enable_foreign_keys(connection) do
      :ok
    else
      {:error, %Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, Error.from_reason(reason)}
    end
  end

  defp configure_connection(_connection, timeout) do
    {:error,
     %Error{
       message:
         ":busy_timeout must be a non-negative integer in milliseconds, got #{inspect(timeout)}"
     }}
  end

  defp enable_foreign_keys(connection) do
    with {:ok, _} <- Native.execute(connection, "PRAGMA foreign_keys = ON", []) do
      case Native.query_rows(connection, "PRAGMA foreign_keys", []) do
        {:ok, {_columns, [[1]]}} ->
          :ok

        {:ok, {_columns, rows}} ->
          {:error,
           %Error{
             message:
               "Turso connection did not enable foreign-key enforcement (PRAGMA foreign_keys returned #{inspect(rows)})"
           }}

        {:error, %Error{} = error} ->
          {:error, error}

        {:error, reason} ->
          {:error, Error.from_reason(reason)}
      end
    else
      {:error, %Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, Error.from_reason(reason)}
    end
  end

  @impl DBConnection
  def disconnect(_error, %__MODULE__{} = state) do
    Native.close_connection(state.connection)
    DatabaseOwner.release(state.owner_key)
    :ok
  end

  @impl DBConnection
  def checkout(state), do: {:ok, state}

  @impl DBConnection
  def ping(%__MODULE__{} = state) do
    case native_query_rows(state.connection, "SELECT 1", [], timeout: 1_000) do
      {:ok, _result} -> {:ok, state}
      {:error, reason} -> {:disconnect, Error.from_reason(reason), state}
    end
  end

  @impl DBConnection
  def handle_status(_opts, %__MODULE__{transaction_depth: depth} = state) do
    {if(depth == 0, do: :idle, else: :transaction), state}
  end

  @impl DBConnection
  def handle_begin(opts, %__MODULE__{} = state) do
    depth = state.transaction_depth + 1
    sql = if opts[:mode] == :savepoint, do: savepoint_sql("SAVEPOINT", depth), else: "BEGIN"
    transaction_result(native_execute(state.connection, sql, [], opts), depth, state)
  end

  @impl DBConnection
  def handle_commit(opts, %__MODULE__{} = state) do
    depth = state.transaction_depth

    if opts[:mode] == :savepoint do
      transaction_result(
        native_execute(state.connection, savepoint_sql("RELEASE SAVEPOINT", depth), [], opts),
        max(depth - 1, 0),
        state
      )
    else
      transaction_result(native_execute(state.connection, "COMMIT", [], opts), 0, state)
    end
  end

  @impl DBConnection
  def handle_rollback(opts, %__MODULE__{} = state) do
    depth = state.transaction_depth

    if opts[:mode] == :savepoint do
      name = savepoint_name(depth)

      with {:ok, _} <- native_execute(state.connection, "ROLLBACK TO SAVEPOINT #{name}", [], opts) do
        transaction_result(
          native_execute(state.connection, "RELEASE SAVEPOINT #{name}", [], opts),
          max(depth - 1, 0),
          state
        )
      else
        {:error, reason} -> {:disconnect, Error.from_reason(reason), state}
      end
    else
      transaction_result(native_execute(state.connection, "ROLLBACK", [], opts), 0, state)
    end
  end

  @impl DBConnection
  def handle_prepare(query, _opts, state), do: {:ok, query, state}

  @impl DBConnection
  def handle_close(_query, _opts, state), do: {:ok, %Result{}, state}

  @impl DBConnection
  def handle_execute(%Query{command: :sync} = query, _params, opts, state) do
    if state.transaction_depth > 0 do
      {:error, %Error{message: "sync cannot run inside a transaction"}, state}
    else
      case SyncDeadline.rust_timeout_ms(opts, System.monotonic_time(:millisecond)) do
        {:ok, timeout_ms} ->
          case Native.sync(state.database, timeout_ms) do
            {:ok, :ok} -> {:ok, query, %Result{}, state}
            {:error, reason} -> error_or_disconnect(reason, state)
          end

        :timeout ->
          error_or_disconnect(
            {:timeout, "sync caller deadline expired before native sync started"},
            state
          )
      end
    end
  end

  def handle_execute(%Query{command: :execute, statement: sql} = query, params, opts, state) do
    case native_execute(state.connection, sql, params, opts) do
      {:ok, affected} -> {:ok, query, %Result{num_rows: affected}, state}
      {:error, reason} -> error_or_disconnect(reason, state)
    end
  end

  def handle_execute(%Query{command: command, statement: sql} = query, params, opts, state)
      when command in [:query, :query_rows] do
    case native_query_rows(state.connection, sql, params, opts) do
      {:ok, {columns, rows}} ->
        {:ok, query, %Result{columns: columns, rows: rows, num_rows: length(rows)}, state}

      {:error, reason} ->
        error_or_disconnect(reason, state)
    end
  end

  def handle_execute(_query, _params, _opts, state) do
    {:error, %Error{message: "unsupported TursoEx query command"}, state}
  end

  defp native_execute(connection, sql, params, opts) do
    case SyncDeadline.sql_timeout_ms(opts) do
      {:ok, timeout_ms} ->
        operation_id = :erlang.unique_integer([:positive, :monotonic])

        with_sql_interrupt(connection, operation_id, timeout_ms, fn ->
          Native.execute(connection, sql, params, timeout_ms, operation_id)
        end)

      :timeout ->
        {:error, {:timeout, "SQL deadline expired before native execution"}}
    end
  end

  defp native_query_rows(connection, sql, params, opts) do
    case SyncDeadline.sql_timeout_ms(opts) do
      {:ok, timeout_ms} ->
        operation_id = :erlang.unique_integer([:positive, :monotonic])

        with_sql_interrupt(connection, operation_id, timeout_ms, fn ->
          Native.query_rows(connection, sql, params, timeout_ms, operation_id)
        end)

      :timeout ->
        {:error, {:timeout, "SQL deadline expired before native execution"}}
    end
  end

  defp sql_timeout_ms(opts), do: SyncDeadline.sql_timeout_ms(opts)

  defp with_sql_interrupt(connection, operation_id, timeout_ms, fun) do
    interrupt_timer = start_sql_interrupt_timer(connection, operation_id, timeout_ms)

    try do
      fun.()
    after
      stop_sql_interrupt_timer(interrupt_timer)
    end
  end

  defp start_sql_interrupt_timer(connection, operation_id, timeout_ms) do
    spawn_monitor(fn ->
      receive do
        :cancel -> :ok
      after
        max(timeout_ms, 1) -> Native.interrupt_connection(connection, operation_id)
      end
    end)
  end

  defp stop_sql_interrupt_timer({timer, monitor}) do
    if Process.alive?(timer), do: send(timer, :cancel)

    receive do
      {:DOWN, ^monitor, :process, ^timer, _reason} -> :ok
    after
      1_000 ->
        Process.exit(timer, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^timer, _reason} -> :ok
        after
          1_000 -> :ok
        end
    end
  end

  @impl DBConnection
  def handle_declare(%Query{statement: sql} = query, params, opts, state) do
    case sql_timeout_ms(opts) do
      {:ok, timeout_ms} ->
        operation_id = :erlang.unique_integer([:positive, :monotonic])

        result =
          with_sql_interrupt(state.connection, operation_id, timeout_ms, fn ->
            Native.open_cursor(state.connection, sql, params, timeout_ms, operation_id)
          end)

        case result do
          {:ok, {cursor, columns}} ->
            {:ok, query, %{cursor: cursor, columns: columns, operation_id: operation_id}, state}

          {:error, reason} ->
            error_or_disconnect(reason, state)
        end

      :timeout ->
        error_or_disconnect({:timeout, "SQL deadline expired before opening the cursor"}, state)
    end
  end

  @impl DBConnection
  def handle_fetch(
        _query,
        %{cursor: cursor, columns: columns, operation_id: operation_id},
        opts,
        state
      ) do
    max_rows = Keyword.get(opts, :max_rows, 500)
    max_bytes = Keyword.get(opts, :max_bytes, 1_048_576)

    if is_integer(max_rows) and max_rows > 0 and is_integer(max_bytes) and max_bytes > 0 do
      case sql_timeout_ms(opts) do
        {:ok, timeout_ms} ->
          result =
            with_sql_interrupt(state.connection, operation_id, timeout_ms, fn ->
              Native.fetch_cursor(
                cursor,
                min(max_rows, 10_000),
                min(max_bytes, 8_388_608),
                timeout_ms
              )
            end)

          case result do
            {:ok, {rows, done?}} ->
              result = %Result{columns: columns, rows: rows, num_rows: length(rows)}
              if done?, do: {:halt, result, state}, else: {:cont, result, state}

            {:error, reason} ->
              error_or_disconnect(reason, state)
          end

        :timeout ->
          error_or_disconnect(
            {:timeout, "SQL deadline expired before fetching cursor rows"},
            state
          )
      end
    else
      {:error,
       %Error{message: ":max_rows and :max_bytes stream options must be positive integers"},
       state}
    end
  end

  @impl DBConnection
  def handle_deallocate(_query, %{cursor: cursor}, _opts, state) do
    case Native.close_cursor(cursor) do
      :ok -> {:ok, %Result{}, state}
      {:error, reason} -> error_or_disconnect(reason, state)
    end
  end

  defp transaction_result({:ok, _}, depth, state) do
    {:ok, %Result{}, %{state | transaction_depth: depth}}
  end

  defp transaction_result({:error, reason}, _depth, state),
    do: {:disconnect, Error.from_reason(reason), state}

  defp error_or_disconnect({code, _message} = reason, state) when code in @disconnect_codes,
    do: {:disconnect, Error.from_reason(reason), state}

  defp error_or_disconnect(reason, state), do: {:error, Error.from_reason(reason), state}

  defp savepoint_sql(command, depth), do: "#{command} #{savepoint_name(depth)}"
  defp savepoint_name(depth), do: @savepoint_prefix <> Integer.to_string(max(depth, 1))
end
