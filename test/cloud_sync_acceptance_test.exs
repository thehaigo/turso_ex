ExUnit.start()
Code.require_file(Path.expand("../scripts/cloud_sync_acceptance.exs", __DIR__))

defmodule TursoCloudSyncSmoke.FakeAdapter do
  def reset(opts \\ []) do
    Process.put(:cloud_smoke_fake_events, [])
    Process.put(:cloud_smoke_fake_sync_count, 0)
    Process.put(:cloud_smoke_fake_failure, Keyword.get(opts, :failure))
    Process.put(:cloud_smoke_fake_row, nil)
    Process.delete(:cloud_smoke_fake_token)
  end

  def events, do: Enum.reverse(Process.get(:cloud_smoke_fake_events, []))

  def record_for_test(event), do: record(event)

  def open(opts) do
    pool = %{database: opts[:database]}
    record({:open, opts[:database], opts[:remote_url], is_binary(opts[:auth_token])})
    {:ok, pool}
  end

  def execute(pool, sql, params) do
    record({:execute, pool.database, sql, params})
    if String.starts_with?(sql, "INSERT INTO "), do: Process.put(:cloud_smoke_fake_row, params)
    {:ok, %{num_rows: if(String.starts_with?(sql, "INSERT INTO "), do: 1, else: 0)}}
  end

  def update_token(_opts, token) do
    record({:update_token, byte_size(token)})
    :ok
  end

  def sync(pool) do
    count = Process.get(:cloud_smoke_fake_sync_count, 0) + 1
    Process.put(:cloud_smoke_fake_sync_count, count)
    record({:sync, pool.database, count})

    if count == 1 do
      case Process.get(:cloud_smoke_fake_failure) do
        :first_sync ->
          secret = Process.get(:cloud_smoke_fake_token, "dummy")
          {:error, RuntimeError.exception("simulated remote error contains #{secret}")}

        {:error, error} ->
          {:error, error}

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  def set_first_sync_error(error), do: Process.put(:cloud_smoke_fake_failure, {:error, error})

  def query(pool, sql, _params) do
    record({:query, pool.database, sql})

    rows =
      if String.starts_with?(sql, "SELECT id, marker FROM ") do
        Process.get(:cloud_smoke_fake_row)
        |> case do
          [id, marker] -> [[id, marker]]
          _ -> []
        end
      else
        []
      end

    {:ok, %{rows: rows, num_rows: length(rows)}}
  end

  def close(pool) do
    record({:close, pool.database})
    :ok
  end

  defp record(event) do
    Process.put(:cloud_smoke_fake_events, [event | Process.get(:cloud_smoke_fake_events, [])])
  end
end

defmodule TursoCloudSyncSmokeTest do
  use ExUnit.Case, async: false

  alias TursoCloudSyncSmoke, as: Runner
  alias TursoCloudSyncSmoke.FakeAdapter, as: Fake

  test "local preflight verifies sync-managed SQL with a dummy endpoint and no sync call" do
    Fake.reset()

    assert :ok = Runner.local_preflight(adapter: Fake)
    events = Fake.events()
    assert [{:open, database, "turso://offline-preflight.turso.io", false} | _] = events

    assert Enum.any?(events, fn
             {:execute, ^database, "CREATE TABLE local_probe_" <> _, []} -> true
             _ -> false
           end)

    assert Enum.any?(events, fn
             {:execute, ^database, "INSERT INTO local_probe_" <> _, [_id, _marker]} -> true
             _ -> false
           end)

    refute Enum.any?(events, &match?({:sync, _, _}, &1))
    refute File.exists?(Path.dirname(database))
  end

  test "mock roundtrip uses two independent /tmp databases and never prints token" do
    Fake.reset()
    token = "INVALID-DUMMY-token-that-must-never-print"
    output = capture_output()

    result =
      Runner.run("turso://smoke-org.turso.io",
        adapter: Fake,
        confirm: fn _plan -> true end,
        token_reader: fn ->
          Fake.record_for_test(:token_requested)
          Process.put(:cloud_smoke_fake_token, token)
          token
        end,
        emit: output.emit
      )

    assert {:ok, plan} = result
    rendered = output.contents.()
    refute String.contains?(rendered, token)
    assert String.contains?(rendered, plan.url)
    assert String.contains?(rendered, plan.marker)
    assert String.contains?(rendered, "PASS: offline write")
    assert String.contains?(rendered, "PASS: generated Cloud table was dropped")
    refute File.exists?(plan.temp_dir)

    opens = for {:open, path, _url, _has_token} <- Fake.events(), do: path
    assert length(opens) == 2
    assert length(Enum.uniq(opens)) == 2
    assert Enum.all?(opens, &String.starts_with?(&1, "/tmp/turso-cloud-sync-smoke-"))

    assert for({:open, _path, url, _has_token} <- Fake.events(), do: url) ==
             ["turso://smoke-org.turso.io", "turso://smoke-org.turso.io"]

    assert for({:open, _path, _url, has_token} <- Fake.events(), do: has_token) == [false, true]

    events = Fake.events()

    insert_index =
      Enum.find_index(events, fn event -> match?({:execute, _, "INSERT INTO " <> _, _}, event) end)

    token_index = Enum.find_index(events, &(&1 == :token_requested))
    assert is_integer(insert_index) and is_integer(token_index) and insert_index < token_index

    assert Enum.any?(events, fn
             {:execute, _path, "DROP TABLE IF EXISTS " <> _, []} -> true
             _ -> false
           end)
  end

  test "declining confirmation creates no files and requests no token" do
    Fake.reset()
    token_reader = fn -> flunk("token reader must not run after cancellation") end
    output = capture_output()

    assert {:cancelled, plan} =
             Runner.run("https://smoke-org.turso.io",
               adapter: Fake,
               confirm: fn _plan -> false end,
               token_reader: token_reader,
               emit: output.emit
             )

    refute File.exists?(plan.temp_dir)
    assert Fake.events() == []
    assert String.contains?(output.contents.(), "No local database was opened")
  end

  test "invalid credential-bearing URL is rejected without echo or adapter calls" do
    Fake.reset()
    sentinel = "INVALID-DUMMY-url-secret"
    output = capture_output()

    assert {:error, :invalid_input, :not_needed} =
             Runner.run("https://smoke-org.turso.io/?token=#{sentinel}",
               adapter: Fake,
               emit: output.emit
             )

    refute String.contains?(output.contents.(), sentinel)
    assert Fake.events() == []
  end

  test "mock transport exception containing dummy token is suppressed" do
    Fake.reset(failure: :first_sync)
    token = "INVALID-DUMMY-token-in-mocked-error"
    output = capture_output()

    assert {:error, :sync_primary, :unconfirmed} =
             Runner.run("turso://smoke-org.turso.io",
               adapter: Fake,
               confirm: fn _plan -> true end,
               token_reader: fn ->
                 Fake.record_for_test(:token_requested)
                 Process.put(:cloud_smoke_fake_token, token)
                 token
               end,
               emit: output.emit
             )

    rendered = output.contents.()
    refute String.contains?(rendered, token)
    refute String.contains?(rendered, "simulated remote error")
    assert String.contains?(rendered, "safe diagnostic: driver_error")
    assert String.contains?(rendered, "Remote cleanup is unconfirmed")
  end

  test "known driver codes are reported while arbitrary error text stays hidden" do
    Fake.reset()
    token = "INVALID-DUMMY-token-within-error"
    output = capture_output()

    Fake.set_first_sync_error(%{
      __struct__: TursoEx.Error,
      code: :constraint,
      message: "private detail #{token}"
    })

    assert {:error, :sync_primary, :unconfirmed} =
             Runner.run("turso://smoke-org.turso.io",
               adapter: Fake,
               confirm: fn _plan -> true end,
               token_reader: fn -> token end,
               emit: output.emit
             )

    rendered = output.contents.()
    assert String.contains?(rendered, "safe diagnostic: constraint")
    refute String.contains?(rendered, token)
    refute String.contains?(rendered, "private detail")
  end

  defp capture_output do
    ref = make_ref()
    Process.put(ref, [])

    %{
      emit: fn line -> Process.put(ref, [line | Process.get(ref, [])]) end,
      contents: fn -> Process.get(ref, []) |> Enum.reverse() |> Enum.join("\n") end
    }
  end
end
