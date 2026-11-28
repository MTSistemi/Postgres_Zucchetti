#!/bin/bash
# This installer was renamed to install_postgres.sh (same repository).
# This file only keeps old links working: it downloads the current
# install_postgres.sh from the main branch and runs it with the same
# arguments and environment (UNATTENDED, POSTGRES_VERSION, ...).
set -euo pipefail

URL="https://raw.githubusercontent.com/MTSistemi/Postgres_Zucchetti/main/install_postgres.sh"

echo "install_postgres_v16_v18_interactive.sh e' stato rinominato in install_postgres.sh: avvio la versione attuale." >&2

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
if command -v curl >/dev/null 2>&1; then
  curl -fsSL "$URL" -o "$tmp"
else
  wget -qO "$tmp" "$URL"
fi
bash "$tmp" "$@"
