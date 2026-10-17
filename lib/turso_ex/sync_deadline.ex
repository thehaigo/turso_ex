defmodule TursoEx.SyncDeadline do
  @moduledoc false

  @db_connection_default_timeout_ms 15_000
  @default_sync_timeout_ms 30_000
  @default_sql_timeout_ms 15_000
  @max_sql_timeout_ms 300_000
  @max_sync_timeout_ms 300_000
  @max_safety_margin_ms 1_000
  @min_sql_safety_margin_ms 10

  @doc false
  def connection_opts(opts, now_ms \\ System.monotonic_time(:millisecond)) do
    case Keyword.get(opts, :timeout, @db_connection_default_timeout_ms) do
      :infinity ->
        opts

      timeout when is_integer(timeout) ->
        # Match DBConnection.Holder.abs_timeout/2 at API entry, so queueing,
        # checkout, and the native sync all consume the same caller budget.
        deadline = min(now_ms + timeout, Keyword.get(opts, :deadline))

        opts
        |> Keyword.put(:timeout, :infinity)
        |> Keyword.put(:deadline, deadline)

      _invalid_timeout ->
        # Leave invalid options to DBConnection's normal validation path.
        opts
    end
  end

  @doc false
  def rust_timeout_ms(opts, now_ms \\ System.monotonic_time(:millisecond)) do
    requested_timeout_ms =
      case Keyword.get(opts, :sync_timeout, @default_sync_timeout_ms) do
        timeout when is_integer(timeout) and timeout > 0 ->
          min(timeout, @max_sync_timeout_ms)

        _invalid_timeout ->
          @default_sync_timeout_ms
      end

    case Keyword.get(opts, :deadline) do
      deadline when is_integer(deadline) ->
        remaining_ms = deadline - now_ms
        margin_ms = min(@max_safety_margin_ms, max(1, div(max(remaining_ms, 0), 10)))
        rust_budget_ms = remaining_ms - margin_ms

        if rust_budget_ms > 0 do
          {:ok, min(requested_timeout_ms, rust_budget_ms)}
        else
          :timeout
        end

      _no_deadline ->
        {:ok, requested_timeout_ms}
    end
  end

  @doc false
  def sql_timeout_ms(opts, now_ms \\ System.monotonic_time(:millisecond)) do
    query_timeout =
      case Keyword.get(opts, :query_timeout, @default_sql_timeout_ms) do
        :infinity -> @max_sql_timeout_ms
        timeout when is_integer(timeout) and timeout > 0 -> min(timeout, @max_sql_timeout_ms)
        _invalid_timeout -> @default_sql_timeout_ms
      end

    deadline =
      case Keyword.get(opts, :deadline) do
        deadline when is_integer(deadline) ->
          deadline

        _missing_deadline ->
          case Keyword.get(opts, :timeout, @db_connection_default_timeout_ms) do
            timeout when is_integer(timeout) and timeout >= 0 -> now_ms + timeout
            _infinite_or_invalid -> nil
          end
      end

    case deadline do
      nil ->
        {:ok, query_timeout}

      deadline ->
        remaining_ms = deadline - now_ms

        margin_ms =
          min(
            @max_safety_margin_ms,
            max(@min_sql_safety_margin_ms, div(max(remaining_ms, 0), 10))
          )

        budget_ms = remaining_ms - margin_ms

        if budget_ms > 0 do
          {:ok, min(query_timeout, budget_ms)}
        else
          :timeout
        end
    end
  end
end
