#!/usr/bin/env bash
set -euo pipefail

# Resolve project root directory regardless of where the script is called from
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8000}"
RELOAD="${RELOAD:-true}"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/venv}"

# Colors for readable output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ---------------------------------------------------------------------------
# 1. Check Python 3
# ---------------------------------------------------------------------------
if ! command -v python3 >/dev/null 2>&1; then
    log_error "python3 is not installed. Please install Python 3.10+ first."
    exit 1
fi
log_info "Using $(python3 --version)"

# ---------------------------------------------------------------------------
# 2. Setup & activate virtual environment
# ---------------------------------------------------------------------------
if [ ! -d "$VENV_DIR" ] || [ ! -f "$VENV_DIR/bin/activate" ]; then
    log_info "Creating virtual environment at $VENV_DIR..."
    python3 -m venv "$VENV_DIR"
    log_ok "Virtual environment created."
fi

# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"
log_ok "Virtual environment activated ($VIRTUAL_ENV)."

# ---------------------------------------------------------------------------
# 3. Install / sync Python dependencies
# ---------------------------------------------------------------------------
if [ -f "$SCRIPT_DIR/requirements.txt" ]; then
    REQ_HASH_FILE="$VENV_DIR/.requirements.sha256"
    CURRENT_HASH="$(sha256sum "$SCRIPT_DIR/requirements.txt" | awk '{print $1}')"
    SAVED_HASH=""
    if [ -f "$REQ_HASH_FILE" ]; then
        SAVED_HASH="$(cat "$REQ_HASH_FILE")"
    fi

    if [ "$CURRENT_HASH" != "$SAVED_HASH" ] || ! python -c "import fastapi, uvicorn, alembic, sqlalchemy, psycopg, pwdlib, pydantic_settings" >/dev/null 2>&1; then
        log_info "Installing/updating dependencies from requirements.txt..."
        if pip install --retries 2 --timeout 10 -r "$SCRIPT_DIR/requirements.txt" -q; then
            echo "$CURRENT_HASH" > "$REQ_HASH_FILE"
            log_ok "Dependencies are up to date."
        elif python -c "import fastapi, uvicorn, alembic, sqlalchemy, psycopg, pwdlib, pydantic_settings" >/dev/null 2>&1; then
            log_warn "Could not reach PyPI to verify all requirements, but core dependencies are already installed."
        else
            log_error "Failed to install required dependencies from requirements.txt."
            exit 1
        fi
    else
        log_ok "Dependencies already up to date (requirements.txt unchanged)."
    fi
else
    log_warn "No requirements.txt found; skipping dependency installation."
fi

# ---------------------------------------------------------------------------
# 4. Ensure .env exists and load environment variables
# ---------------------------------------------------------------------------
if [ ! -f "$SCRIPT_DIR/.env" ]; then
    log_warn ".env file not found. Creating default .env..."
    GENERATED_SECRET="$(python -c "import secrets; print(secrets.token_hex(32))")"
    cat > "$SCRIPT_DIR/.env" <<EOF
DATABASE_URL=postgresql+psycopg://fastapi_user:1234@localhost:5432/fastapi_db
SECRET_KEY=${GENERATED_SECRET}
ALGORITHM=HS256
ACCESS_TOKEN_EXPIRE_MINUTES=30
EOF
    log_ok "Created default .env file."
fi

set -a
# shellcheck disable=SC1091
source "$SCRIPT_DIR/.env"
set +a

if [ -z "${DATABASE_URL:-}" ]; then
    log_error "DATABASE_URL is not set in .env."
    exit 1
fi

# ---------------------------------------------------------------------------
# 5. Parse DATABASE_URL and ensure PostgreSQL is running & database exists
# ---------------------------------------------------------------------------
read -r DB_USER DB_PASS DB_HOST DB_PORT DB_NAME < <(
    python -c "
import os
from urllib.parse import urlparse
u = urlparse(os.environ['DATABASE_URL'])
print(u.username or '', u.password or '', u.hostname or 'localhost', u.port or 5432, (u.path or '').lstrip('/'))
"
)

wait_for_postgres() {
    local host="$1"
    local port="$2"
    local retries=15
    while [ "$retries" -gt 0 ]; do
        if command -v pg_isready >/dev/null 2>&1; then
            if pg_isready -h "$host" -p "$port" >/dev/null 2>&1; then
                return 0
            fi
        else
            if python -c "import socket; s=socket.create_connection(('$host', int('$port')), timeout=1); s.close()" >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 1
        retries=$((retries - 1))
    done
    return 1
}

check_pg_up() {
    if command -v pg_isready >/dev/null 2>&1; then
        pg_isready -h "$DB_HOST" -p "$DB_PORT" >/dev/null 2>&1
    else
        python -c "import socket; s=socket.create_connection(('$DB_HOST', int('$DB_PORT')), timeout=1); s.close()" >/dev/null 2>&1
    fi
}

if ! check_pg_up; then
    if [ "$DB_HOST" = "localhost" ] || [ "$DB_HOST" = "127.0.0.1" ]; then
        log_warn "PostgreSQL is not running on ${DB_HOST}:${DB_PORT}. Attempting to start it..."
        pg_started=false
        if [ "$(id -u)" -eq 0 ] && command -v service >/dev/null 2>&1; then
            service postgresql start && pg_started=true || true
        elif command -v sudo >/dev/null 2>&1 && command -v service >/dev/null 2>&1; then
            sudo service postgresql start && pg_started=true || true
        elif command -v pg_ctlcluster >/dev/null 2>&1; then
            if sudo pg_ctlcluster 18 main start 2>/dev/null || sudo pg_ctlcluster 16 main start 2>/dev/null; then
                pg_started=true
            fi
        fi

        if [ "$pg_started" = true ] && wait_for_postgres "$DB_HOST" "$DB_PORT"; then
            log_ok "PostgreSQL started on ${DB_HOST}:${DB_PORT}."
        else
            log_error "Could not start PostgreSQL on ${DB_HOST}:${DB_PORT}. Please start PostgreSQL and re-run."
            exit 1
        fi
    else
        log_error "PostgreSQL at ${DB_HOST}:${DB_PORT} is unreachable."
        exit 1
    fi
else
    log_ok "PostgreSQL is running on ${DB_HOST}:${DB_PORT}."
fi

# Verify DB connection; if role/database doesn't exist on localhost, try to provision it
test_db_connection() {
    python -c "
import os
from sqlalchemy import create_engine, text
engine = create_engine(os.environ['DATABASE_URL'])
with engine.connect() as conn:
    conn.execute(text('SELECT 1'))
" >/dev/null 2>&1
}

if ! test_db_connection; then
    if { [ "$DB_HOST" = "localhost" ] || [ "$DB_HOST" = "127.0.0.1" ]; } && command -v sudo >/dev/null 2>&1 && command -v psql >/dev/null 2>&1; then
        log_warn "Database '$DB_NAME' or user '$DB_USER' not ready. Attempting automatic PostgreSQL provisioning..."
        sudo -u postgres psql -v ON_ERROR_STOP=0 <<EOSQL >/dev/null 2>&1 || true
DO \$\$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${DB_USER}') THEN
        CREATE ROLE "${DB_USER}" WITH LOGIN PASSWORD '${DB_PASS}';
    END IF;
END
\$\$;
SELECT 'CREATE DATABASE "${DB_NAME}" OWNER "${DB_USER}"'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${DB_NAME}')\gexec
GRANT ALL PRIVILEGES ON DATABASE "${DB_NAME}" TO "${DB_USER}";
EOSQL
    fi

    if ! test_db_connection; then
        log_error "Failed to connect to database using DATABASE_URL (${DB_HOST}:${DB_PORT}/${DB_NAME})."
        exit 1
    fi
fi
log_ok "Database connection verified (${DB_HOST}:${DB_PORT}/${DB_NAME})."

# ---------------------------------------------------------------------------
# 6. Run Alembic database migrations
# ---------------------------------------------------------------------------
if [ -f "$SCRIPT_DIR/alembic.ini" ]; then
    log_info "Applying database migrations (alembic upgrade head)..."
    alembic upgrade head
    log_ok "Database migrations are up to date."
fi

# ---------------------------------------------------------------------------
# 7. Check if target port is already in use
# ---------------------------------------------------------------------------
if python -c "import socket, sys; s=socket.socket(); err=s.connect_ex(('127.0.0.1', int('$PORT'))); s.close(); sys.exit(0 if err == 0 else 1)" 2>/dev/null; then
    log_error "Port $PORT is already in use. Stop the existing process or run with PORT=<other_port> ./run.sh"
    exit 1
fi

# ---------------------------------------------------------------------------
# 8. Start FastAPI application with Uvicorn
# ---------------------------------------------------------------------------
UVICORN_ARGS=(app.main:app --host "$HOST" --port "$PORT")
if [ "$RELOAD" = "true" ]; then
    UVICORN_ARGS+=(--reload)
fi

log_info "Starting Enterprise EMS on http://${HOST}:${PORT} (Docs: http://${HOST}:${PORT}/docs)..."
exec uvicorn "${UVICORN_ARGS[@]}"
