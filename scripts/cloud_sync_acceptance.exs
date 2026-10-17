defmodule TursoCloudSyncSmoke do
  @moduledoc false

  @pool_key {__MODULE__, :pools}
  @state_key {__MODULE__, :state}
  @nonce_regex ~r/\A[a-f0-9]{24}\z/
  @offline_preflight_url "turso://offline-preflight.turso.io"

  def main(["--preflight"]) do
    silence_normal_logs()

    if native_nif_ready?() do
      IO.puts("NIF_PREFLIGHT_OK")
      :ok
    else
      IO.puts("NIF_PREFLIGHT_FAILED")
      {:error, :nif_load_failed}
    end
  end

  def main(["--local-preflight"]) do
    silence_normal_logs()

    case local_preflight() do
      :ok ->
        IO.puts("LOCAL_PREFLIGHT_OK")
        :ok

      {:error, safe_code} ->
        IO.puts("LOCAL_PREFLIGHT_FAILED:" <> safe_code_name(safe_code))
        {:error, :local_preflight}
    end
  end

  def main(["--validate-url", url]) do
    case validate_url(url) do
      {:ok, _safe_url} ->
        IO.puts("URL_OK")
        :ok

      {:error, _} ->
        IO.puts("URL_REJECTED")
        {:error, :invalid_url}
    end
  end

  def main(["--execute", url, nonce]) do
    case IO.read(:stdio, :line) |> normalize_confirmation() do
      true ->
        case run(url,
               nonce: nonce,
               confirm: fn _plan -> true end,
               token_reader: &read_token_pipe/0
             ) do
          {:ok, _report} -> :ok
          {:error, _phase, _cleanup} -> {:error, :smoke_failed}
          _ -> {:error, :not_started}
        end

      false ->
        IO.puts("Not started: confirmation was missing. No database was opened.")
        {:error, :confirmation}
    end
  rescue
    _ ->
      IO.puts("Not started: input handling failed. No diagnostic details were printed.")
      {:error, :input}
  catch
    _, _ ->
      IO.puts("Not started: input handling failed. No diagnostic details were printed.")
      {:error, :input}
  end

  def main(_), do: {:error, :unsupported_invocation}

  def run(url, opts \\ []) do
    emit = Keyword.get(opts, :emit, &IO.puts/1)
    adapter = Keyword.get(opts, :adapter, TursoCloudSyncSmoke.TursoAdapter)
    confirm = Keyword.get(opts, :confirm, fn _plan -> false end)
    token_reader = Keyword.get(opts, :token_reader, &read_token_pipe/0)

    with {:ok, safe_url} <- validate_url(url),
         {:ok, plan} <- build_plan(safe_url, opts) do
      print_plan(plan, emit)

      if safe_confirm(confirm, plan) do
        execute(plan, adapter, token_reader, emit)
      else
        emit.("Cancelled. No local database was opened and no token was requested.")
        {:cancelled, plan}
      end
    else
      {:error, _} ->
        emit.("Not started: URL or run plan rejected. No input value was echoed.")
        {:error, :invalid_input, :not_needed}
    end
  end

  def local_preflight(opts \\ []) do
    adapter = Keyword.get(opts, :adapter, TursoCloudSyncSmoke.TursoAdapter)

    if adapter != TursoCloudSyncSmoke.TursoAdapter or native_nif_ready?() do
      nonce = random_nonce()
      temp_dir = Path.join("/tmp", "turso-cloud-local-preflight-" <> nonce)
      table = "local_probe_" <> nonce
      marker = "local-preflight-" <> nonce
      database = Path.join(temp_dir, "probe.db")

      opts = [
        database: database,
        remote_url: @offline_preflight_url,
        auth_token: nil,
        pool_size: 1
      ]

      case create_private_temp_dir(temp_dir) do
        :ok ->
          result =
            case safe_call(:local_preflight_open, fn -> adapter.open(opts) end) do
              {:ok, pool} ->
                if is_pid(pool), do: Process.unlink(pool)

                try do
                  with {:ok, _} <-
                         safe_call(:local_preflight_create, fn ->
                           adapter.execute(
                             pool,
                             "CREATE TABLE #{table} (id TEXT PRIMARY KEY, marker TEXT NOT NULL)",
                             []
                           )
                         end),
                       {:ok, _} <-
                         safe_call(:local_preflight_insert, fn ->
                           adapter.execute(
                             pool,
                             "INSERT INTO #{table}(id, marker) VALUES (?, ?)",
                             [nonce, marker]
                           )
                         end),
                       {:ok, %{rows: [[^nonce, ^marker]]}} <-
                         safe_call(:local_preflight_read, fn ->
                           adapter.query(
                             pool,
                             "SELECT id, marker FROM #{table} ORDER BY id",
                             []
                           )
                         end) do
                    :ok
                  else
                    {:error, _phase, safe_code} -> {:error, safe_code}
                    _ -> {:error, :readback_mismatch}
                  end
                after
                  safe_call(:local_preflight_close, fn -> adapter.close(pool) end)
                end

              {:error, _phase, safe_code} ->
                {:error, safe_code}
            end

          remove_temp_dir(temp_dir)
          result

        {:error, _} ->
          {:error, :temp_directory_unavailable}
      end
    else
      {:error, :nif_load_failed}
    end
  rescue
    _ -> {:error, :driver_error}
  catch
    _, _ -> {:error, :driver_error}
  end

  def validate_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    if trimmed != url or url == "" or String.contains?(url, ["\n", "\r"]) do
      {:error, :invalid_url}
    else
      uri = URI.parse(url)
      valid_scheme = uri.scheme in ["turso", "https"]

      valid_host =
        is_binary(uri.host) and
          Regex.match?(~r/\A[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?\z/, uri.host) and
          String.ends_with?(String.downcase(uri.host), ".turso.io")

      valid_port = is_nil(uri.port) or (uri.port > 0 and uri.port <= 65_535)

      if valid_scheme and valid_host and valid_port and is_nil(uri.userinfo) and
           uri.path in [nil, ""] and is_nil(uri.query) and is_nil(uri.fragment) do
        {:ok, url}
      else
        {:error, :invalid_url}
      end
    end
  rescue
    _ -> {:error, :invalid_url}
  end

  def validate_url(_), do: {:error, :invalid_url}

  defp build_plan(url, opts) do
    nonce = Keyword.get(opts, :nonce, random_nonce())

    if is_binary(nonce) and Regex.match?(@nonce_regex, nonce) do
      table = "codex_sync_smoke_" <> nonce
      marker = "synthetic-smoke-" <> nonce
      temp_root = Keyword.get(opts, :temp_root, "/tmp")
      temp_dir = Path.join(temp_root, "turso-cloud-sync-smoke-" <> nonce)

      {:ok,
       %{
         url: url,
         nonce: nonce,
         table: table,
         marker: marker,
         temp_dir: temp_dir,
         writer_db: Path.join(temp_dir, "writer.db"),
         verifier_db: Path.join(temp_dir, "verifier.db")
       }}
    else
      {:error, :invalid_plan}
    end
  rescue
    _ -> {:error, :invalid_plan}
  end

  defp random_nonce do
    :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
  end

  defp print_plan(plan, emit) do
    emit.("")
    emit.("Target Cloud URL: #{plan.url}")
    emit.("Only this synthetic table and row will be written:")
    emit.("  CREATE TABLE #{plan.table} (id TEXT PRIMARY KEY, marker TEXT NOT NULL)")
    emit.("  INSERT id=#{inspect(plan.nonce)}, marker=#{inspect(plan.marker)}")

    emit.(
      "After separate-database verification, the runner will DROP this generated table and verify its removal."
    )

    emit.("Temporary local files: #{plan.writer_db} and #{plan.verifier_db}")

    emit.(
      "The sync protocol pulls remote changes into these disposable local files; the runner removes them at exit."
    )
  end

  defp normalize_confirmation(value) when is_binary(value), do: String.trim(value) == "YES"
  defp normalize_confirmation(_), do: false

  defp safe_confirm(confirm, plan) do
    confirm.(plan) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp execute(plan, adapter, token_reader, emit) do
    silence_normal_logs()
    Process.put(@pool_key, [])

    Process.put(@state_key, %{
      writer: nil,
      verifier: nil,
      token_installed: false,
      remote_sync_attempted: false
    })

    try do
      case create_private_temp_dir(plan.temp_dir) do
        :ok ->
          workflow_result =
            try do
              run_workflow(plan, adapter, token_reader)
            rescue
              _ -> {:error, :unexpected, :unexpected_runtime}
            catch
              _, _ -> {:error, :unexpected, :unexpected_runtime}
            end

          cleanup_status = cleanup_remote(plan, adapter)
          close_pools(adapter)
          local_cleanup_status = remove_temp_dir(plan.temp_dir)
          report_result(workflow_result, cleanup_status, local_cleanup_status, plan, emit)

        {:error, _} ->
          emit.("Failed before opening a database. No detailed error was printed.")
          {:error, :temp_directory, :not_needed}
      end
    after
      Process.delete(@pool_key)
      Process.delete(@state_key)
    end
  end

  defp create_private_temp_dir(path) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok ->
            :ok

          {:error, _} ->
            File.rm_rf(path)
            {:error, :unavailable}
        end

      {:error, _} ->
        {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp remove_temp_dir(path) do
    case File.rm_rf(path) do
      {:ok, _removed} -> :removed
      {:error, _reason, _failed_path} -> :failed
    end
  rescue
    _ -> :failed
  end

  defp run_workflow(plan, adapter, token_reader) do
    writer_opts = [database: plan.writer_db, remote_url: plan.url, auth_token: nil, pool_size: 1]

    with {:ok, writer} <- open_pool(:open_writer, adapter, writer_opts),
         :ok <-
           exec_sql(
             :create_table,
             adapter,
             writer,
             "CREATE TABLE #{plan.table} (id TEXT PRIMARY KEY, marker TEXT NOT NULL)",
             []
           ),
         :ok <-
           exec_sql(
             :insert_row,
             adapter,
             writer,
             "INSERT INTO #{plan.table}(id, marker) VALUES (?, ?)",
             [plan.nonce, plan.marker]
           ),
         {:ok, token} <- get_token(token_reader),
         :ok <- install_token(adapter, writer_opts, token),
         :ok <- sync_primary(adapter, writer),
         verifier_opts = [
           database: plan.verifier_db,
           remote_url: plan.url,
           auth_token: token,
           pool_size: 1
         ],
         {:ok, verifier} <- open_pool(:open_verifier, adapter, verifier_opts),
         :ok <- sync_verifier(adapter, verifier),
         :ok <- verify_row(adapter, verifier, plan) do
      :ok
    end
  end

  defp open_pool(phase, adapter, opts) do
    case safe_call(phase, fn -> adapter.open(opts) end) do
      {:ok, pool} ->
        if is_pid(pool), do: Process.unlink(pool)
        Process.put(@pool_key, [pool | Process.get(@pool_key, [])])
        state = Process.get(@state_key, %{})
        key = if phase == :open_writer, do: :writer, else: :verifier
        Process.put(@state_key, Map.put(state, key, pool))
        {:ok, pool}

      error ->
        error
    end
  end

  defp exec_sql(phase, adapter, pool, sql, params) do
    case safe_call(phase, fn -> adapter.execute(pool, sql, params) end) do
      {:ok, _result} -> :ok
      {:error, _, _} = error -> error
    end
  end

  defp get_token(token_reader) do
    token = token_reader.()

    token =
      case token do
        {:ok, value} -> value
        value -> value
      end

    normalized =
      cond do
        is_binary(token) -> String.trim_trailing(token, "\r\n")
        is_list(token) -> token |> List.to_string() |> String.trim_trailing("\r\n")
        true -> ""
      end

    if normalized == "", do: {:error, :token_input, :input_unavailable}, else: {:ok, normalized}
  rescue
    _ -> {:error, :token_input, :input_unavailable}
  catch
    _, _ -> {:error, :token_input, :input_unavailable}
  end

  defp install_token(adapter, opts, token) do
    case safe_call(:install_token, fn -> adapter.update_token(opts, token) end) do
      {:ok, _} ->
        state = Process.get(@state_key, %{})
        Process.put(@state_key, Map.put(state, :token_installed, true))
        :ok

      {:error, _, _} = error ->
        error
    end
  end

  defp sync_primary(adapter, writer) do
    mark_remote_sync_attempted()

    case safe_call(:sync_primary, fn -> adapter.sync(writer) end) do
      {:ok, _} -> :ok
      {:error, _, _} = error -> error
    end
  end

  defp sync_verifier(adapter, verifier) do
    case safe_call(:sync_verifier, fn -> adapter.sync(verifier) end) do
      {:ok, _} -> :ok
      {:error, _, _} = error -> error
    end
  end

  defp verify_row(adapter, verifier, plan) do
    case safe_call(:verify_row, fn ->
           adapter.query(verifier, "SELECT id, marker FROM #{plan.table} ORDER BY id", [])
         end) do
      {:ok, %{rows: [[id, marker]]}} when id == plan.nonce and marker == plan.marker -> :ok
      _ -> {:error, :verify_row, :readback_mismatch}
    end
  end

  defp cleanup_remote(plan, adapter) do
    state = Process.get(@state_key, %{})

    if state[:remote_sync_attempted] and state[:token_installed] and state[:writer] do
      with {:ok, _} <-
             safe_call(:cleanup_drop, fn ->
               adapter.execute(state.writer, "DROP TABLE IF EXISTS #{plan.table}", [])
             end),
           {:ok, _} <- safe_call(:cleanup_sync_writer, fn -> adapter.sync(state.writer) end),
           :confirmed <- confirm_remote_absence(adapter, state.verifier || state.writer, plan) do
        :confirmed
      else
        _ -> :unconfirmed
      end
    else
      :not_needed
    end
  rescue
    _ -> :unconfirmed
  catch
    _, _ -> :unconfirmed
  end

  defp confirm_remote_absence(adapter, verifier, plan) do
    state = Process.get(@state_key, %{})

    with {:ok, _} <-
           if(state.verifier,
             do: safe_call(:cleanup_sync_verifier, fn -> adapter.sync(verifier) end),
             else: {:error, :no_verifier}
           ),
         {:ok, %{rows: []}} <-
           safe_call(:cleanup_verify, fn ->
             adapter.query(
               verifier,
               "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = ?",
               [plan.table]
             )
           end) do
      :confirmed
    else
      _ -> :unconfirmed
    end
  end

  defp report_result(:ok, :confirmed, :removed, plan, emit) do
    emit.(
      "PASS: offline write, authenticated pull/push, and independent local-database readback matched exactly."
    )

    emit.(
      "PASS: generated Cloud table was dropped and its absence confirmed through the second database."
    )

    emit.("PASS: temporary local databases removed.")
    {:ok, Map.put(plan, :temporary_files, :removed)}
  end

  defp report_result(:ok, :confirmed, :failed, plan, emit) do
    emit.(
      "Sync/readback passed and the generated Cloud table was removed, but local temporary cleanup failed."
    )

    report_local_cleanup(:failed, plan, emit)
    {:error, :local_cleanup, :confirmed}
  end

  defp report_result(:ok, cleanup, local_cleanup, plan, emit) do
    emit.(
      "Sync/readback passed, but Cloud cleanup could not be confirmed. Generated table may remain: #{plan.table}"
    )

    emit.("Cleanup SQL for this generated test table: DROP TABLE IF EXISTS #{plan.table};")
    report_local_cleanup(local_cleanup, plan, emit)
    {:error, :cleanup, cleanup}
  end

  defp report_result({:error, phase, safe_code}, cleanup, local_cleanup, plan, emit) do
    emit.(
      "Cloud sync check failed during phase #{phase_name(phase)} (safe diagnostic: #{safe_code_name(safe_code)})."
    )

    if cleanup == :unconfirmed do
      emit.("Remote cleanup is unconfirmed; the unique generated table may remain: #{plan.table}")
      emit.("Cleanup SQL for this generated test table: DROP TABLE IF EXISTS #{plan.table};")
    else
      emit.("Generated Cloud table cleanup: #{cleanup_name(cleanup)}.")
    end

    report_local_cleanup(local_cleanup, plan, emit)
    {:error, phase, cleanup}
  end

  defp report_result(_other, cleanup, local_cleanup, plan, emit) do
    report_result({:error, :unexpected, :unexpected_runtime}, cleanup, local_cleanup, plan, emit)
  end

  defp report_local_cleanup(:removed, _plan, emit),
    do: emit.("Temporary local database directory removed.")

  defp report_local_cleanup(:failed, plan, emit),
    do:
      emit.(
        "Temporary local cleanup failed; inspect and remove only this generated directory: #{plan.temp_dir}"
      )

  defp cleanup_name(:confirmed), do: "confirmed removed"
  defp cleanup_name(:not_needed), do: "not needed; no Cloud sync was attempted"
  defp cleanup_name(_), do: "unconfirmed"

  defp phase_name(:open_writer), do: "local database open"
  defp phase_name(:create_table), do: "local synthetic table creation"
  defp phase_name(:insert_row), do: "local synthetic row insert"
  defp phase_name(:token_input), do: "hidden token input"
  defp phase_name(:install_token), do: "in-memory token installation"
  defp phase_name(:sync_primary), do: "first authenticated pull/push"
  defp phase_name(:open_verifier), do: "second temporary database open"
  defp phase_name(:sync_verifier), do: "second-database pull/push"
  defp phase_name(:verify_row), do: "exact row readback"
  defp phase_name(:unexpected), do: "unexpected runtime failure"
  defp phase_name(_), do: "database operation"

  defp mark_remote_sync_attempted do
    state = Process.get(@state_key, %{})
    Process.put(@state_key, Map.put(state, :remote_sync_attempted, true))
  end

  defp close_pools(adapter) do
    Process.get(@pool_key, [])
    |> Enum.each(fn pool ->
      safe_call(:close_pool, fn -> adapter.close(pool) end)
    end)
  end

  defp safe_call(phase, fun) do
    case fun.() do
      :ok -> {:ok, :ok}
      {:ok, value} -> {:ok, value}
      {:error, detail} -> {:error, phase, safe_error_code(detail)}
      _ -> {:error, phase, :driver_error}
    end
  rescue
    error -> {:error, phase, safe_error_code(error)}
  catch
    _kind, _reason -> {:error, phase, :driver_error}
  end

  defp safe_error_code(:nif_not_loaded), do: :nif_load_failed
  defp safe_error_code(:queue_timeout), do: :connection_unavailable

  defp safe_error_code({code, _message}) when code in [:busy, :constraint, :io, :timeout, :error],
    do: code

  defp safe_error_code(%{__struct__: TursoEx.Error, code: code})
       when code in [:busy, :constraint, :io, :timeout, :error],
       do: code

  defp safe_error_code(%{__struct__: DBConnection.ConnectionError, reason: reason})
       when reason in [:queue_timeout, :connection_not_available, :checkout_timeout],
       do: :connection_unavailable

  defp safe_error_code(%{__struct__: UndefinedFunctionError, module: TursoEx.Native}),
    do: :nif_load_failed

  defp safe_error_code(_), do: :driver_error

  defp safe_code_name(:busy), do: "busy"
  defp safe_code_name(:constraint), do: "constraint"
  defp safe_code_name(:io), do: "storage_io"
  defp safe_code_name(:timeout), do: "timeout"
  defp safe_code_name(:error), do: "engine_error"
  defp safe_code_name(:connection_unavailable), do: "connection_unavailable"
  defp safe_code_name(:nif_load_failed), do: "nif_load_failed"
  defp safe_code_name(:readback_mismatch), do: "readback_mismatch"
  defp safe_code_name(:unexpected_runtime), do: "unexpected_runtime"
  defp safe_code_name(:input_unavailable), do: "input_unavailable"
  defp safe_code_name(:temp_directory_unavailable), do: "temp_directory_unavailable"
  defp safe_code_name(_), do: "driver_error"

  defp native_nif_ready? do
    Code.ensure_loaded?(TursoEx.Native) and
      Enum.all?(
        [
          open_sync: 3,
          execute: 5,
          query_rows: 5,
          sync: 2,
          update_token: 2,
          acquire_migration_lock: 2,
          release_migration_lock: 1
        ],
        fn {function, arity} -> :erlang.function_exported(TursoEx.Native, function, arity) end
      )
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp silence_normal_logs do
    if Code.ensure_loaded?(Logger), do: Logger.configure(level: :emergency)
  rescue
    _ -> :ok
  end

  defp read_token_pipe do
    case IO.read(:stdio, :eof) do
      value when is_binary(value) -> String.trim_trailing(value, "\r\n")
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end
end

defmodule TursoCloudSyncSmoke.TursoAdapter do
  @moduledoc false

  def open(opts), do: apply(TursoEx, :start_link, [opts])
  def execute(pool, sql, params), do: apply(TursoEx, :execute, [pool, sql, params])
  def query(pool, sql, params), do: apply(TursoEx, :query, [pool, sql, params])
  def sync(pool), do: apply(TursoEx, :sync, [pool])
  def update_token(opts, token), do: apply(TursoEx, :update_token, [opts, token])
  def close(pool), do: Supervisor.stop(pool, :normal, 5_000)
end

case System.argv() do
  ["--preflight"] ->
    if TursoCloudSyncSmoke.main(System.argv()) == :ok, do: System.halt(0), else: System.halt(1)

  ["--local-preflight"] ->
    if TursoCloudSyncSmoke.main(System.argv()) == :ok, do: System.halt(0), else: System.halt(1)

  ["--validate-url", _url] ->
    if TursoCloudSyncSmoke.main(System.argv()) == :ok, do: System.halt(0), else: System.halt(1)

  ["--execute", _url, _nonce] ->
    if TursoCloudSyncSmoke.main(System.argv()) == :ok, do: System.halt(0), else: System.halt(1)

  _ ->
    :ok
end
