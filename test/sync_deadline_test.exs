defmodule TursoEx.SyncDeadlineTest do
  use ExUnit.Case, async: true

  alias TursoEx.SyncDeadline

  test "the default DBConnection caller budget is shared with the Rust sync deadline" do
    opts = SyncDeadline.connection_opts([], 1_000)

    assert opts[:timeout] == :infinity
    assert opts[:deadline] == 16_000
    assert length(opts) == 2
    assert {:ok, 14_000} = SyncDeadline.rust_timeout_ms(opts, 1_000)
  end

  test "a custom caller timeout and explicit deadline use the earlier bound" do
    opts = SyncDeadline.connection_opts([timeout: 5_000, deadline: 4_000], 1_000)

    assert opts[:timeout] == :infinity
    assert opts[:deadline] == 4_000
    assert {:ok, 2_700} = SyncDeadline.rust_timeout_ms(opts, 1_000)
  end

  test "a custom sync timeout can be shorter than the remaining caller budget" do
    opts = SyncDeadline.connection_opts([timeout: 5_000, sync_timeout: 250], 1_000)

    assert {:ok, 250} = SyncDeadline.rust_timeout_ms(opts, 1_000)
  end

  test "the native call is skipped when no caller budget remains" do
    opts = SyncDeadline.connection_opts([timeout: 5_000], 1_000)

    assert :timeout = SyncDeadline.rust_timeout_ms(opts, 6_000)
  end

  test "infinite caller waits retain a finite explicit deadline when supplied" do
    opts = SyncDeadline.connection_opts([timeout: :infinity, deadline: 5_500], 1_000)

    assert opts[:timeout] == :infinity
    assert opts[:deadline] == 5_500
    assert {:ok, 4_050} = SyncDeadline.rust_timeout_ms(opts, 1_000)
  end

  test "infinite caller waits without a deadline are bounded by sync_timeout" do
    assert {:ok, 30_000} =
             [timeout: :infinity]
             |> SyncDeadline.connection_opts(1_000)
             |> SyncDeadline.rust_timeout_ms(1_000)

    assert {:ok, 300_000} =
             SyncDeadline.rust_timeout_ms([timeout: :infinity, sync_timeout: 900_000], 1_000)
  end

  test "SQL timeout is bounded by the caller deadline with a safety margin" do
    assert {:ok, 90} = SyncDeadline.sql_timeout_ms([timeout: 100], 1_000)
    assert {:ok, 60} = SyncDeadline.sql_timeout_ms([timeout: 1_000, query_timeout: 60], 1_000)
    assert :timeout = SyncDeadline.sql_timeout_ms([timeout: 10], 1_000)
  end
end
