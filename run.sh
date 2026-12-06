#!/usr/bin/env bash
# Single-command launcher: starts the backend, the Vite dev server, and
# opens the browser. Ctrl-C cleans both up. While it runs, a watchdog polls
# the backend and restarts it if it stops answering.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

LOCAL_ENV="${DESKBOOKS_ENV_FILE:-$ROOT/.env.local}"
if [[ -f "$LOCAL_ENV" ]]; then
  # Local, gitignored machine settings. This is intentionally shell syntax so
  # paths with spaces can be quoted normally.
  # shellcheck disable=SC1090
  source "$LOCAL_ENV"
fi

FRONTEND_PORT="${PORT:-${FRONTEND_PORT:-5173}}"
BACKEND_PORT="${API_PORT:-${BACKEND_PORT:-}}"
OPEN_BROWSER="${OPEN_BROWSER:-1}"

usage() {
  cat <<'EOF'
Usage: ./run.sh [--port PORT] [--api-port PORT] [--data-dir PATH] [--no-open]

Examples:
  ./run.sh
  ./run.sh --port 5172
  ./run.sh --port 5172 --api-port 8766 --data-dir "$HOME/Library/Application Support/DeskBooks"
EOF
}

validate_port() {
  local label="$1"
  local value="$2"
  if [[ ! "$value" =~ ^[0-9]+$ ]] || (( value < 1 || value > 65535 )); then
    echo "$label must be an integer port from 1 to 65535; got: $value" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--port)
      FRONTEND_PORT="${2:?missing port}"
      shift 2
      ;;
    --port=*)
      FRONTEND_PORT="${1#*=}"
      shift
      ;;
    -a|--api-port)
      BACKEND_PORT="${2:?missing api port}"
      shift 2
      ;;
    --api-port=*)
      BACKEND_PORT="${1#*=}"
      shift
      ;;
    --data-dir)
      export PFA_DATA_DIR="${2:?missing data dir}"
      shift 2
      ;;
    --data-dir=*)
      export PFA_DATA_DIR="${1#*=}"
      shift
      ;;
    --no-open)
      OPEN_BROWSER=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$BACKEND_PORT" ]]; then
  if [[ "$FRONTEND_PORT" == "5173" ]]; then
    BACKEND_PORT=8765
  else
    BACKEND_PORT=8766
  fi
fi
validate_port "frontend port" "$FRONTEND_PORT"
validate_port "backend port" "$BACKEND_PORT"

BACKEND_PID=""
FRONTEND_PID=""

# Watchdog timing, in seconds. The backend is probed every HEALTH_INTERVAL;
# HEALTH_FAILS_BEFORE_RESTART misses in a row (about 30s) trigger a restart,
# which rides out an ordinary auto-reload. After MAX_RESTARTS restarts that
# didn't help, the watchdog stops restarting and waits for the backend to
# come back on its own (a code fix that triggers an auto-reload, say).
HEALTH_INTERVAL=10
HEALTH_TIMEOUT=5
HEALTH_FAILS_BEFORE_RESTART=3
MAX_RESTARTS=3

# Every process below $1, depth-first. `uv run` and `npm run` are wrappers,
# so the servers themselves are grandchildren of this script.
descendants() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null || true); do
    echo "$child"
    descendants "$child"
  done
}

# Stop $1 and everything below it: ask nicely, then force whatever is left.
# A wedged process can ignore SIGTERM, and until it is gone it keeps its
# port.
stop_tree() {
  local root="$1" pids pid
  [[ -n "$root" ]] || return 0
  pids="$root $(descendants "$root" | tr '\n' ' ')"
  # stderr is silenced for the whole block so bash's own "Terminated"
  # notice for the reaped child doesn't land in the output.
  {
    # shellcheck disable=SC2086
    kill $pids || true
    for _ in $(seq 1 25); do
      local alive=0
      for pid in $pids; do
        if kill -0 "$pid"; then alive=1; fi
      done
      [[ "$alive" == "0" ]] && break
      sleep 0.2
    done
    # shellcheck disable=SC2086
    kill -9 $pids || true
    wait "$root" || true
  } 2>/dev/null
}

cleanup() {
  trap - INT TERM EXIT
  # Nothing was started (a failed prereq or a taken port): nothing to stop.
  [[ -n "$BACKEND_PID$FRONTEND_PID" ]] || return 0
  echo ""
  echo "stopping…"
  stop_tree "$BACKEND_PID"
  stop_tree "$FRONTEND_PID"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# --- prereqs ---
command -v uv >/dev/null 2>&1 || { echo "uv not found. Install: https://docs.astral.sh/uv/" >&2; exit 1; }
command -v npm >/dev/null 2>&1 || { echo "npm not found. Install Node.js first." >&2; exit 1; }

# --- ports ---
# Both servers bind a fixed port and die if it is taken. Uvicorn's own
# message is a bare "[Errno 48] Address already in use", so name the holder
# here: usually another ./run.sh, and its directory says which checkout.
port_listeners() {
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sort -un || true
}

# Print who is listening on port $2, each line prefixed with $1. Returns 1
# when nothing is.
describe_port() {
  local prefix="$1" port="$2" pids pid dir
  pids="$(port_listeners "$port")"
  [[ -n "$pids" ]] || return 1
  for pid in $pids; do
    echo "$prefix   pid $pid, up $(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' '): $(ps -o command= -p "$pid" 2>/dev/null)"
    dir="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
    [[ -z "$dir" ]] || echo "$prefix     running in $dir"
  done
  echo "$prefix stop it with: kill $(echo $pids)"
}

require_free_port() {
  local label="$1" port="$2" flag="$3"
  (echo > "/dev/tcp/127.0.0.1/${port}") 2>/dev/null || return 0
  echo "[setup] port ${port} (${label}) is already in use:" >&2
  if ! describe_port "[setup]" "$port" >&2; then
    echo "[setup]   it is not one of your processes; try: sudo lsof -nP -iTCP:${port} -sTCP:LISTEN" >&2
  fi
  echo "[setup] or start on another port: ./run.sh ${flag} PORT" >&2
  exit 1
}

# For a server that has just exited: a port that is still held went to
# something else (a restart that raced another launch, say).
report_lost_port() {
  local holders
  holders="$(describe_port "$1" "$2")" || return 0
  echo "$1 port $2 is held by:"
  echo "$holders"
}

require_free_port "backend" "$BACKEND_PORT" "--api-port"
require_free_port "frontend" "$FRONTEND_PORT" "--port"

# --- backend ---
cd "$ROOT/backend"

if [[ ! -d .venv ]]; then
  echo "[setup] creating Python venv with uv…"
  uv venv --python 3.11 .venv
  uv pip install -e .
fi

# Bootstrap is idempotent and seeds generic starter data for empty profiles.
echo "[setup] bootstrapping active profile (idempotent)…"
uv run python -m app.bootstrap

CORS_ORIGINS="${PFA_CORS_ORIGINS:-http://localhost:${FRONTEND_PORT},http://127.0.0.1:${FRONTEND_PORT}}"

start_backend() {
  cd "$ROOT/backend"
  PFA_ALLOW_SHUTDOWN=1 PFA_CORS_ORIGINS="$CORS_ORIGINS" uv run uvicorn app.main:app --host 127.0.0.1 --port "$BACKEND_PORT" --log-level warning --reload --reload-dir app &
  BACKEND_PID=$!
}

backend_healthy() {
  curl -fsS -m "$HEALTH_TIMEOUT" -o /dev/null "http://127.0.0.1:${BACKEND_PORT}/api/health" 2>/dev/null
}

# With --reload, uvicorn is a file watcher plus the worker that serves
# requests. The watcher holds the port and never notices a dead or stuck
# worker, so the worker is the process worth reporting on.
backend_worker_pid() {
  local pid
  for pid in $(descendants "$BACKEND_PID"); do
    if ps -o command= -p "$pid" 2>/dev/null | grep -q "multiprocessing.spawn"; then
      echo "$pid"
      return 0
    fi
  done
}

watchdog_log() {
  echo "[watchdog] $(date '+%Y-%m-%d %H:%M:%S') $*"
}

# Record what the unresponsive backend looked like before it is replaced;
# afterwards there is nothing left to inspect.
report_backend_state() {
  local worker
  worker="$(backend_worker_pid)"
  watchdog_log "backend processes (STAT T = suspended, Z = dead):"
  # shellcheck disable=SC2046
  ps -o pid,ppid,stat,etime,rss,command -p "$BACKEND_PID" $(descendants "$BACKEND_PID") 2>/dev/null | sed 's/^/[watchdog]   /' || true
  if [[ -z "$worker" ]]; then
    watchdog_log "the worker process is gone; only the file watcher was holding port ${BACKEND_PORT}"
    return 0
  fi
  # The backend dumps every thread's stack to this terminal on SIGUSR1
  # (see app/main.py). A dump that never appears is itself a finding: the
  # worker is suspended or stuck outside Python.
  watchdog_log "the worker (pid ${worker}) is alive but not answering; asking it for a thread dump:"
  kill -USR1 "$worker" 2>/dev/null || true
  sleep 1
}

echo "[backend] uvicorn http://127.0.0.1:${BACKEND_PORT} (auto-reload)"
start_backend

# --- frontend ---
cd "$ROOT/frontend"
if [[ ! -d node_modules ]]; then
  echo "[setup] installing frontend deps…"
  npm install --silent
fi

echo "[frontend] vite http://localhost:${FRONTEND_PORT}"
PFA_API_TARGET="http://127.0.0.1:${BACKEND_PORT}" npm run dev -- --host 127.0.0.1 --port "$FRONTEND_PORT" --strictPort &
FRONTEND_PID=$!

# Wait for Vite to actually listen before opening the browser. Otherwise the
# first tab can hit a connection-refused on slow machines.
echo -n "[frontend] waiting for vite to listen…"
for _ in $(seq 1 60); do
  if (echo > "/dev/tcp/127.0.0.1/${FRONTEND_PORT}") 2>/dev/null; then
    echo " ready"
    break
  fi
  # Bail if the backend or frontend has already died.
  if ! kill -0 "$BACKEND_PID" 2>/dev/null || ! kill -0 "$FRONTEND_PID" 2>/dev/null; then
    echo " process exited before vite was ready"
    exit 1
  fi
  sleep 0.5
done

if [[ "$OPEN_BROWSER" != "0" ]] && command -v open >/dev/null 2>&1; then
  open "http://localhost:${FRONTEND_PORT}" || true
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "[watchdog] curl not found; the backend will not be restarted if it stops answering"
  HEALTH_INTERVAL=0
fi

ticks=0
health_fails=0
restarts=0
gave_up=0
while true; do
  if ! kill -0 "$BACKEND_PID" 2>/dev/null; then
    echo "[backend] stopped"
    report_lost_port "[backend]" "$BACKEND_PORT"
    exit 0
  fi
  if ! kill -0 "$FRONTEND_PID" 2>/dev/null; then
    echo "[frontend] stopped"
    report_lost_port "[frontend]" "$FRONTEND_PORT"
    exit 0
  fi
  sleep 1

  ticks=$((ticks + 1))
  if [[ "$HEALTH_INTERVAL" == "0" ]] || (( ticks % HEALTH_INTERVAL != 0 )); then
    continue
  fi
  if backend_healthy; then
    if (( restarts > 0 || gave_up == 1 )); then
      watchdog_log "backend is answering again"
    fi
    health_fails=0
    restarts=0
    gave_up=0
    continue
  fi
  health_fails=$((health_fails + 1))
  if (( gave_up == 1 || health_fails < HEALTH_FAILS_BEFORE_RESTART )); then
    continue
  fi

  watchdog_log "backend has not answered /api/health for $((health_fails * HEALTH_INTERVAL))s"
  report_backend_state
  if (( restarts >= MAX_RESTARTS )); then
    watchdog_log "restarting ${MAX_RESTARTS} times did not help; leaving the backend alone."
    watchdog_log "look for a Python error above. Fix it and save (auto-reload picks it up), or Ctrl-C and rerun ./run.sh."
    gave_up=1
    continue
  fi
  restarts=$((restarts + 1))
  watchdog_log "restarting the backend (attempt ${restarts} of ${MAX_RESTARTS})…"
  stop_tree "$BACKEND_PID"
  start_backend
  health_fails=0
done
