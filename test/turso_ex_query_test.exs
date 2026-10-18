defmodule TursoEx.QueryTest do
  use ExUnit.Case, async: false

  alias TursoEx.Query

  setup do
    previous_datetime_type = Application.get_env(:turso_ex, :datetime_type)

    on_exit(fn ->
      case previous_datetime_type do
        nil -> Application.delete_env(:turso_ex, :datetime_type)
        value -> Application.put_env(:turso_ex, :datetime_type, value)
      end
    end)

    :ok
  end

  test "encodes DateTime and NaiveDateTime with ISO-8601 precision" do
    Application.delete_env(:turso_ex, :datetime_type)

    datetime = ~U[2026-10-18 09:30:00.123456Z]
    naive_datetime = ~N[2026-10-18 09:30:00.123456]

    assert DBConnection.Query.encode(%Query{}, [datetime, naive_datetime], []) == [
             "2026-10-18T09:30:00.123456Z",
             "2026-10-18T09:30:00.123456"
           ]
  end

  test "normalizes offset DateTime parameters before encoding" do
    datetime = ~U[2026-10-18 09:30:00.123456Z]

    offset_datetime = %{
      datetime
      | time_zone: "UTC+05:30",
        zone_abbr: "UTC+05:30",
        utc_offset: 19_800
    }

    assert DBConnection.Query.encode(%Query{}, [offset_datetime], []) == [
             "2026-10-18T04:00:00.123456Z"
           ]
  end

  test "uses the configured text datetime codec for UTC and naive values" do
    Application.put_env(:turso_ex, :datetime_type, :text_datetime)

    datetime = ~U[2026-10-18 09:30:00.123456Z]
    naive_datetime = ~N[2026-10-18 09:30:00.123456]

    assert DBConnection.Query.encode(%Query{}, [datetime, naive_datetime], []) == [
             "2026-10-18 09:30:00",
             "2026-10-18 09:30:00"
           ]
  end

  test "leaves nil, numbers, strings, and blobs unchanged" do
    params = [nil, -42, 3.14, "plain text", <<0, 255>>, {:blob, <<0, 255>>}]

    assert DBConnection.Query.encode(%Query{}, params, []) == params
  end

  test "Turso compares offset datetime strings by their normalized UTC values" do
    path = temp_path()
    refute File.exists?(path)

    {:ok, pool} = TursoEx.start_link(database: path, pool_size: 1)
    Process.unlink(pool)

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      cleanup(path)
    end)

    offset_datetime = %{
      ~U[2026-10-18 09:30:00.123456Z]
      | time_zone: "UTC+05:30",
        zone_abbr: "UTC+05:30",
        utc_offset: 19_800
    }

    later_utc_datetime = ~U[2026-10-18 04:15:00Z]
    naive_datetime = ~N[2026-10-18 09:30:00.123456]

    assert {:ok, %TursoEx.Result{rows: [[1]]}} =
             TursoEx.query(pool, "SELECT ? < ?", [offset_datetime, later_utc_datetime])

    assert {:ok, %TursoEx.Result{rows: [[encoded_datetime, encoded_naive_datetime]]}} =
             TursoEx.query(pool, "SELECT ?, ?", [offset_datetime, naive_datetime])

    assert encoded_datetime == "2026-10-18T04:00:00.123456Z"
    assert encoded_naive_datetime == "2026-10-18T09:30:00.123456"
  end

  defp temp_path do
    Path.join(
      System.tmp_dir!(),
      "turso_ex_query_datetime_#{System.pid()}_#{System.unique_integer([:positive])}.db"
    )
  end

  defp cleanup(path) do
    Enum.each([path, path <> "-wal", path <> "-shm"], &File.rm/1)
  end
end
