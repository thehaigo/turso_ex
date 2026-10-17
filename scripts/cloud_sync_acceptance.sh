#!/bin/bash
# Token is read with terminal echo disabled, kept unexported, and sent to Mix on stdin only.
# The worker reads it after the initial synthetic local write; errors never print raw details.
set -euo pipefail
set +x
umask 077
# Do not inherit common Turso token variables; the runner accepts only the hidden TTY input.
unset TURSO_AUTH_TOKEN TURSO_TOKEN LIBSQL_AUTH_TOKEN

runner="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/turso_cloud_sync_smoke.exs"

classify_preflight_log() {
  local log_file="$1"

  if grep -Eiq 'failed to load native root CA certificates|no native root CA certificates|failed to load (user|admin) trust settings' "$log_file"; then
    echo "native_certificate_store_unavailable"
  elif grep -Eiq 'failed to acquire filesystem lock using TCP' "$log_file"; then
    echo "mix_lock_unavailable"
  elif grep -Eq '^LOCAL_PREFLIGHT_FAILED:nif_load_failed$' "$log_file" || grep -Eiq 'bad_lib.*TursoEx\.Native|Function not found.*TursoEx\.Native' "$log_file"; then
    echo "nif_load_failed"
  elif grep -Eq '^LOCAL_PREFLIGHT_FAILED:connection_unavailable$' "$log_file"; then
    echo "connection_unavailable"
  elif grep -Eq '^LOCAL_PREFLIGHT_FAILED:(busy|constraint|storage_io|timeout|engine_error|readback_mismatch|driver_error|temp_directory_unavailable)$' "$log_file"; then
    sed -n 's/^LOCAL_PREFLIGHT_FAILED:\(.*\)$/\1/p' "$log_file" | head -n 1
  elif grep -Eiq 'SyntaxError|CompileError|could not load|no such file|unknown option' "$log_file"; then
    echo "runner_load_failed"
  else
    echo "mix_start_failed"
  fi
}

report_preflight_failure() {
  local failure_code="$1"

  case "$failure_code" in
    mix_lock_unavailable)
      echo "Mix could not acquire its local filesystem lock (safe diagnostic: $failure_code). Close competing Mix runs and retry. No Cloud URL or token was requested." >&2
      ;;
    nif_load_failed)
      echo "The Elixir stubs and prebuilt Turso NIF do not match (safe diagnostic: $failure_code). If needed, run 'MIX_ENV=dev mix compile' from the project root, then retry. No Cloud URL or token was requested." >&2
      ;;
    native_certificate_store_unavailable)
      echo "The Turso sync engine could not initialize the OS certificate store (safe diagnostic: $failure_code). Restore native certificate-store access, then retry. No Cloud URL or token was requested." >&2
      ;;
    connection_unavailable)
      echo "The sync-managed local database did not become available (safe diagnostic: $failure_code). Check local database startup and OS certificate-store access. No Cloud URL or token was requested." >&2
      ;;
    runner_load_failed)
      echo "The local smoke runner could not be loaded (safe diagnostic: $failure_code). Check that the task files are intact. No Cloud URL or token was requested." >&2
      ;;
    mix_start_failed)
      echo "Mix did not complete the preflight command (safe diagnostic: $failure_code). Check the local Elixir/Mix installation and project startup. No Cloud URL or token was requested." >&2
      ;;
    *)
      echo "Local preflight failed (safe diagnostic: $failure_code). No Cloud URL or token was requested." >&2
      ;;
  esac
}

if [[ ! -f mix.exs || ! -f _build/dev/lib/turso_ex/ebin/Elixir.TursoEx.beam || ! -f priv/native/libturso_ex.so ]]; then
  echo "Run from an already compiled /Users/shou/phoenix/turso_ex checkout. This runner will not build Rust or fetch dependencies." >&2
  exit 2
fi

if ! command -v elixir >/dev/null 2>&1 || ! command -v mix >/dev/null 2>&1; then
  echo "Elixir and Mix must already be installed." >&2
  exit 2
fi

preflight_log="$(/usr/bin/mktemp /tmp/turso-cloud-preflight.XXXXXX)" || {
  echo "Could not create a private preflight log. No URL or token was requested." >&2
  exit 2
}

if MIX_ENV=dev mix run --no-listeners --no-compile --no-start -e 'IO.write("MIX_RUN_OK")' >"$preflight_log" 2>&1 && grep -Fxq "MIX_RUN_OK" "$preflight_log"; then
  rm -f "$preflight_log"
else
  failure_code="$(classify_preflight_log "$preflight_log")"
  rm -f "$preflight_log"
  report_preflight_failure "$failure_code"
  exit 2
fi

# Exercise NIF loading and a sync-managed local CREATE/INSERT/SELECT before
# asking for a Cloud URL or token. The dummy endpoint is never contacted and
# this disposable database is removed by the runner.
preflight_log="$(/usr/bin/mktemp /tmp/turso-cloud-preflight.XXXXXX)" || {
  echo "Could not create a private preflight log. No Cloud URL or token was requested." >&2
  exit 2
}

if TURSO_CLOUD_SYNC_RUNNER="$runner" MIX_ENV=dev mix run --no-listeners --no-compile --no-start -e 'Code.require_file(System.fetch_env!("TURSO_CLOUD_SYNC_RUNNER")); case TursoCloudSyncSmoke.main(["--local-preflight"]) do :ok -> :ok; _ -> System.halt(1) end' >"$preflight_log" 2>&1 && grep -Fxq "LOCAL_PREFLIGHT_OK" "$preflight_log"; then
  rm -f "$preflight_log"
else
  failure_code="$(classify_preflight_log "$preflight_log")"
  rm -f "$preflight_log"
  report_preflight_failure "$failure_code"
  exit 2
fi

if ! IFS= read -r -p "Turso Cloud URL (turso://… or https://…): " remote_url </dev/tty; then
  echo "No URL entered; stopping." >&2
  exit 2
fi

if ! validation="$(elixir "$runner" --validate-url "$remote_url" 2>/dev/null)" || [[ "$validation" != "URL_OK" ]]; then
  echo "URL rejected. Use a Turso Cloud URL without credentials, path, query, or fragment." >&2
  exit 2
fi

nonce="$(/usr/bin/od -An -N12 -tx1 /dev/urandom | /usr/bin/tr -d ' \n')"
if [[ ! "$nonce" =~ ^[a-f0-9]{24}$ ]]; then
  echo "Could not create a safe run identifier; stopping." >&2
  exit 2
fi

table="codex_sync_smoke_${nonce}"
marker="synthetic-smoke-${nonce}"
temp_dir="/tmp/turso-cloud-sync-smoke-${nonce}"

printf '\nTarget Cloud URL: %s\n' "$remote_url"
printf 'Only this synthetic table and row will be written:\n'
printf '  CREATE TABLE %s (id TEXT PRIMARY KEY, marker TEXT NOT NULL)\n' "$table"
printf '  INSERT id="%s", marker="%s"\n' "$nonce" "$marker"
printf 'After separate-database verification, the runner will DROP this generated table and verify its removal.\n'
printf 'Temporary local DBs: %s/writer.db and %s/verifier.db\n' "$temp_dir" "$temp_dir"
printf 'The initial sync can pull existing remote changes into these disposable local DBs; both are removed at exit.\n\n'

printf 'Type YES to continue: '
if ! IFS= read -r answer </dev/tty || [[ "$answer" != "YES" ]]; then
  echo "Cancelled. No local database was opened and no token was requested."
  exit 0
fi

if ! /bin/stty -g </dev/tty >/dev/null 2>&1; then
  echo "This terminal cannot verify hidden input. No token was requested; run from a normal interactive Terminal." >&2
  exit 2
fi

tty_settings="$(/bin/stty -g </dev/tty)" || {
  echo "Could not save terminal settings. No token was requested." >&2
  exit 2
}

unset token
token=""
export -n token 2>/dev/null || true
tty_echo_disabled=0
restore_sensitive_state() {
  if [[ "$tty_echo_disabled" == "1" ]]; then
    /bin/stty "$tty_settings" </dev/tty >/dev/null 2>&1 || true
  fi
  unset token
}
trap restore_sensitive_state EXIT
trap 'exit 130' HUP INT TERM

if ! /bin/stty -echo </dev/tty >/dev/null 2>&1; then
  echo "Could not disable terminal echo. No token was requested." >&2
  exit 2
fi
tty_echo_disabled=1
printf 'Cloud access token (hidden): ' >/dev/tty
if ! IFS= read -r token </dev/tty; then
  printf '\nToken input failed; stopping without connecting.\n' >/dev/tty
  exit 2
fi
if ! /bin/stty "$tty_settings" </dev/tty >/dev/null 2>&1; then
  echo "Could not restore terminal settings. Stopping before network access." >&2
  exit 2
fi
tty_echo_disabled=0
printf '\n' >/dev/tty

if [[ -z "$token" ]]; then
  echo "No token entered; stopping without connecting." >&2
  exit 2
fi

set +e
builtin printf 'YES\n%s' "$token" | MIX_ENV=dev mix run --no-listeners --no-compile --no-start "$runner" --execute "$remote_url" "$nonce"
pipeline_status=("${PIPESTATUS[@]}")
set -e

unset token
trap - EXIT HUP INT TERM

if (( pipeline_status[0] != 0 )); then
  echo "Could not pass the confirmed input to the runner. No raw token was printed." >&2
  exit 2
fi

exit "${pipeline_status[1]}"
