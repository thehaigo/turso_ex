defmodule TursoEx.DatabaseOwner do
  @moduledoc false
  use GenServer

  alias TursoEx.Native

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, Keyword.put_new(opts, :name, __MODULE__))
  end

  def acquire(key, opts) do
    GenServer.call(__MODULE__, {:acquire, key, opts, self()}, :infinity)
  end

  def release(key) do
    GenServer.call(__MODULE__, {:release, key, self()}, :infinity)
  end

  def update_token(key, remote_url, token) when is_binary(token) do
    GenServer.call(__MODULE__, {:update_token, key, remote_url, token}, :infinity)
  end

  @impl true
  def init(_state),
    do:
      {:ok,
       %{entries: %{}, monitors: %{}, pid_keys: %{}, auth_tokens: %{}, sync_paths: MapSet.new()}}

  @impl true
  def handle_call({:acquire, key, opts, pid}, _from, state) do
    case state.pid_keys[pid] do
      nil ->
        acquire_entry(key, opts, pid, state)

      ^key ->
        acquire_entry(key, opts, pid, state)

      _other_key ->
        {:reply,
         {:error,
          %TursoEx.Error{
            message: "one DBConnection process cannot own more than one Turso database"
          }}, state}
    end
  end

  def handle_call({:release, key, pid}, _from, state) do
    {:reply, :ok, release_connection(key, pid, state)}
  end

  def handle_call({:update_token, key, remote_url, token}, _from, state) do
    case state.entries[key] do
      %{kind: :sync, remote_url: ^remote_url, database: database} when is_binary(remote_url) ->
        case Native.update_token(database, token) do
          {:ok, :ok} -> {:reply, :ok, put_in(state.auth_tokens[{key, remote_url}], token)}
          {:error, reason} -> {:reply, {:error, TursoEx.Error.from_reason(reason)}, state}
        end

      %{kind: :sync} ->
        message =
          if is_nil(remote_url) do
            "remote_url is not configured for this sync database"
          else
            "remote_url does not match the open Turso database"
          end

        {:reply, {:error, %TursoEx.Error{message: message}}, state}

      %{kind: :local} ->
        {:reply, {:error, %TursoEx.Error{message: "database was opened without a sync endpoint"}},
         state}

      nil ->
        {:reply, {:error, %TursoEx.Error{message: "database is not open"}}, state}
    end
  end

  defp acquire_entry(key, opts, pid, state) do
    with {:ok, entry, state} <- ensure_entry(key, opts, state),
         {:ok, state} <- monitor_connection(key, pid, entry, state) do
      {:reply, {:ok, entry.database}, state}
    else
      {:error, reason, state} ->
        state = close_if_unused(state, key)
        {:reply, {:error, TursoEx.Error.from_reason(reason)}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    case state.monitors[monitor] do
      {^pid, key} ->
        {:noreply, state |> forget_monitor(monitor, pid, key) |> close_if_unused(key)}

      _ ->
        {:noreply, state}
    end
  end

  defp ensure_entry(key, opts, state) do
    case Map.fetch(state.entries, key) do
      {:ok, entry} ->
        if same_configuration?(entry, opts) do
          {:ok, entry, state}
        else
          {:error, {:error, "database path is already open with a different sync configuration"},
           state}
        end

      :error ->
        case open_configuration(opts) do
          {:ok, :local, nil} ->
            if MapSet.member?(state.sync_paths, key) do
              {:error,
               {:error,
                "database path is sync-managed in this application; reopen it with sync_enabled: true"},
               state}
            else
              open_entry(key, opts, :local, nil, state)
            end

          {:ok, :sync, remote_url} ->
            retained_token = state.auth_tokens[{key, remote_url}]
            open_entry(key, opts, :sync, remote_url, state, retained_token)

          {:error, reason} ->
            {:error, reason, state}
        end
    end
  end

  defp open_configuration(opts) do
    remote_url = Keyword.get(opts, :remote_url)

    case {remote_url, Keyword.get(opts, :sync_enabled, false)} do
      {nil, false} ->
        {:ok, :local, nil}

      {nil, true} ->
        {:ok, :sync, nil}

      {remote_url, sync_enabled} when is_binary(remote_url) and is_boolean(sync_enabled) ->
        {:ok, :sync, remote_url}

      {_, _} ->
        {:error, {:error, "remote_url must be a string and sync_enabled must be a boolean"}}
    end
  end

  defp same_configuration?(entry, opts) do
    case open_configuration(opts) do
      {:ok, kind, remote_url} -> entry.kind == kind and entry.remote_url == remote_url
      {:error, _reason} -> false
    end
  end

  defp open_entry(key, opts, :local, nil, state) do
    path = native_database_path(key, opts)

    case Native.open_local(path) do
      {:ok, database} -> store_entry(key, database, :local, nil, state)
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp open_entry({:memory, _remote_url}, _opts, :sync, nil, state, _retained_token) do
    {:error, {:error, "deferred remote_url requires a file-backed database"}, state}
  end

  defp open_entry(key, opts, :sync, remote_url, state, retained_token) do
    path = native_database_path(key, opts)
    token = retained_token || resolve_token(Keyword.get(opts, :auth_token))

    with {:ok, ca_bundle_pem} <- TursoEx.RootCertificates.prepare_for_sync() do
      case Native.open_sync(path, remote_url, token, ca_bundle_pem) do
        {:ok, database} -> store_entry(key, database, :sync, remote_url, state)
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp store_entry(key, database, kind, remote_url, state) do
    entry = %{database: database, kind: kind, remote_url: remote_url, pids: MapSet.new()}
    state = put_in(state.entries[key], entry)
    state = if kind == :sync, do: update_in(state.sync_paths, &MapSet.put(&1, key)), else: state
    {:ok, entry, state}
  end

  defp resolve_token(token) when is_function(token, 0), do: token.()
  defp resolve_token(token) when is_binary(token), do: token
  defp resolve_token(_), do: nil

  defp native_database_path({:memory, _remote_url}, opts) do
    case Keyword.fetch!(opts, :database) do
      :memory -> ":memory:"
      path -> path
    end
  end

  defp native_database_path(path, _opts) when is_binary(path), do: path

  defp monitor_connection(key, pid, entry, state) do
    case state.pid_keys[pid] do
      ^key ->
        {:ok, state}

      nil ->
        monitor = Process.monitor(pid)
        entry = %{entry | pids: MapSet.put(entry.pids, pid)}

        {:ok,
         state
         |> put_in([:entries, key], entry)
         |> put_in([:monitors, monitor], {pid, key})
         |> put_in([:pid_keys, pid], key)}

      _other_key ->
        {:error, {:error, "one DBConnection process cannot own more than one Turso database"},
         state}
    end
  end

  defp release_connection(key, pid, state) do
    case state.pid_keys[pid] do
      ^key ->
        monitor =
          Enum.find_value(state.monitors, fn
            {monitor, {^pid, ^key}} -> monitor
            _ -> nil
          end)

        if monitor do
          Process.demonitor(monitor, [:flush])
          state |> forget_monitor(monitor, pid, key) |> close_if_unused(key)
        else
          state
        end

      _ ->
        state
    end
  end

  defp forget_monitor(state, monitor, pid, key) do
    state = update_in(state.monitors, &Map.delete(&1, monitor))
    state = update_in(state.pid_keys, &Map.delete(&1, pid))

    update_in(state.entries[key], fn
      nil -> nil
      entry -> %{entry | pids: MapSet.delete(entry.pids, pid)}
    end)
  end

  defp close_if_unused(state, key) do
    case state.entries[key] do
      %{pids: pids, database: database} ->
        if MapSet.size(pids) == 0 do
          Native.close_database(database)
          update_in(state.entries, &Map.delete(&1, key))
        else
          state
        end

      _ ->
        state
    end
  end
end
