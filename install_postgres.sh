#!/bin/bash
# Installer PostgreSQL 16 / 18 per Debian (applicativi Zucchetti AGO/Presenze, o metriks)
# Autore: Polo Informatico
# Nome del file: install_postgres.sh
# Revisione: 1.03 (query statistics for tuning: pg_stat_statements + auto_explain in
#                  shared_preload_libraries, track_io_timing, slow statement log >= 5 s,
#                  in conf.d/observability.conf; extension created in db postgres and
#                  template1. OBSERVABILITY=0 skips it; expand-disk and rename-vg come from
#                  the single disk-tools.sh 4.0.0 in /usr/local/sbin, linked by both names)
#            1.02 (la password dell'utente postgres non sta piu' nello script pubblico: si
#                  scarica da updates.poloinformatico.it/scripts/postgres/ con UTENTE E
#                  PASSWORD DEL PANNELLO, come le configurazioni di install_tomcat.sh;
#                  variabili DL_UTENTE e DL_PASSWORD. Il backup giornaliero la legge da
#                  /root/.pgpass invece di averla scritta dentro)
#            1.01 (menu di versione e data directory: [ ! -t 2 ] invece di [ ! -t 1 ], che
#                  dentro $(...) e' sempre vero e faceva installare sempre la 16 in /zucchetti
#                  senza chiedere; rename-vg ed expand-disk scaricati da
#                  updates.poloinformatico.it, e un loro download fallito non ferma piu'
#                  l'installazione, che a quel punto e' gia' completa)
#            1.00 (install_postgres_v16_v18_interactive.sh, giugno 2026)
#
# Uso:
#   bash -c "$(wget -qLO - https://updates.poloinformatico.it/scripts/install_postgres.sh)"
# Non presidiato:
#   DL_UTENTE=download@... DL_PASSWORD=... UNATTENDED=1 POSTGRES_VERSION=18 POSTGRES_DATA_DIR=/metriks/PostgreSQL/18/data bash install_postgres.sh
#
# La password dell'utente postgres si scarica dal pannello (vedi prepara_password): serve un
# utente del pannello col permesso "Scaricare i file degli installer".
# ATTENZIONE: con ENABLE_ROOT_SSH_PASSWORD=1 (predefinito) abilita l'accesso root via SSH con
# password. Disattivarlo se la macchina non e' solo in rete interna.
set -e

UNATTENDED="${UNATTENDED:-0}"
TIMEZONE="${TIMEZONE:-Europe/Rome}"
ENABLE_ROOT_SSH_PASSWORD="${ENABLE_ROOT_SSH_PASSWORD:-1}"
OBSERVABILITY="${OBSERVABILITY:-1}"
POSTGRES_VERSION="${POSTGRES_VERSION:-${PG_VERSION:-}}"
POSTGRES_DATA_DIR="${POSTGRES_DATA_DIR:-${DATA_DIR:-}}"
# Utente e password del pannello updates.poloinformatico.it con cui si scarica la password di
# postgres. L'utente deve avere il permesso "Scaricare i file degli installer" (c'e' un utente
# dedicato). Vuoti = li chiede all'avvio (la password senza eco).
DL_UTENTE="${DL_UTENTE:-}"
DL_PASSWORD="${DL_PASSWORD:-}"
PG_CONF_URL="https://updates.poloinformatico.it/scripts/postgres"
# File di configurazione di wget con utente e password del pannello: cosi' la password non
# compare sulla riga di comando (visibile con ps). Lo crea prepara_password, lo toglie l'uscita.
DL_WGETRC=""
POSTGRES_PASSWORD=""
trap '[ -n "$DL_WGETRC" ] && rm -f "$DL_WGETRC"' EXIT

# Verifica che lo script venga eseguito come root
if [ "$EUID" -ne 0 ]; then
  echo "Errore: Lo script deve essere eseguito come root"
  exit 1
fi

# Funzione per mostrare un messaggio informativo
show_info() {
  if [ "$UNATTENDED" = "1" ] || [ ! -t 1 ] || ! command -v whiptail >/dev/null 2>&1; then
    echo "[$1] $2"
    return
  fi
  whiptail --title "$1" --infobox "$2" 6 80
  sleep 1.5
}

# Funzione per mostrare un errore
show_error() {
  local message="$1"
  echo "$message" >&2
  if [ "$UNATTENDED" = "1" ] || [ ! -t 1 ] || ! command -v whiptail >/dev/null 2>&1; then
    exit 1
  fi
  whiptail --title "Errore Critico" --msgbox "$message" 20 80 1
  exit 1
}

# Imposta o aggiunge un parametro in postgresql.conf
set_postgresql_conf() {
  local key="$1"
  local value="$2"
  local file="$3"

  if grep -Eq "^[#[:space:]]*${key}[[:space:]]*=" "$file"; then
    sed -ri "s|^[#[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|" "$file"
  else
    echo "${key} = ${value}" >> "$file"
  fi
}

# Rileva le sottoreti IPv4 direttamente connesse (LAN locale + VPN ZeroTier),
# escludendo loopback, link-local, Docker e bridge/virtuali interni.
# Stampa una CIDR per riga (es. 192.168.20.0/24, 10.0.100.0/23).
detect_pg_hba_subnets() {
  ip -o -f inet route show scope link 2>/dev/null | while read -r net _ dev _; do
    # Solo sottoreti in formato CIDR (scarta le rotte host singole, es. DHCP)
    case "$net" in
      */*) ;;
      *) continue ;;
    esac
    case "$dev" in
      lo|docker*|br-*|veth*|virbr*|cni*|flannel*|kube*|tap*|tun*) continue ;;
    esac
    case "$net" in
      127.*|169.254.*) continue ;;
    esac
    echo "$net"
  done | sort -u
}

# Genera un pg_hba.conf pulito e leggibile: nessun commento tranne l'intestazione
# delle colonne, autenticazione md5 ovunque (postgres locale compreso) e
# autorizzazione automatica delle sottoreti LAN/ZeroTier rilevate.
generate_pg_hba() {
  local file="$1"
  {
    echo "# TYPE  DATABASE        USER            ADDRESS                 METHOD"
    printf '%-8s%-16s%-16s%-24s%s\n' "local" "all" "postgres" "" "md5"
    printf '%-8s%-16s%-16s%-24s%s\n' "local" "all" "all" "" "md5"
    printf '%-8s%-16s%-16s%-24s%s\n' "host" "all" "all" "127.0.0.1/32" "md5"
    printf '%-8s%-16s%-16s%-24s%s\n' "host" "all" "all" "::1/128" "md5"
    detect_pg_hba_subnets | while read -r subnet; do
      [ -n "$subnet" ] && printf '%-8s%-16s%-16s%-24s%s\n' "host" "all" "all" "$subnet" "md5"
    done
  } > "$file"
  chown postgres:postgres "$file"
  chmod 640 "$file"
}

# Genera zucchetti.conf con tuning DINAMICO calcolato su RAM e vCPU della macchina
# (stile PGTune profilo OLTP/web) + parallelismo dinamico + ottimizzazioni
# specifiche per gli applicativi Zucchetti (AGO / Presenze) e resilienza delle
# connessioni su VPN ZeroTier.
generate_zucchetti_conf() {
  local conf_file="$1"
  local RAM_MB CORES SHARED_BUFFERS EFFECTIVE_CACHE MAINT_WORK_MEM WORK_MEM_MB WAL_BUFFERS
  local MAX_CONN MAX_WORKER_PROCESSES MAX_PARALLEL_WORKERS MAX_PARALLEL_PER_GATHER MAX_PARALLEL_MAINT
  local MIN_WAL MAX_WAL AV_WORKERS

  RAM_MB=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
  [ -n "$RAM_MB" ] && [ "$RAM_MB" -gt 0 ] 2>/dev/null || RAM_MB=4096
  CORES=$(nproc 2>/dev/null || echo 2)
  [ "$CORES" -ge 1 ] 2>/dev/null || CORES=1

  # Connessioni: profilo Zucchetti multi-Tomcat (AGO + Presenze, più pool)
  MAX_CONN=200

  # Memoria (PGTune: 25% / 75% / RAM/16)
  SHARED_BUFFERS=$((RAM_MB / 4))
  EFFECTIVE_CACHE=$((RAM_MB * 3 / 4))
  MAINT_WORK_MEM=$((RAM_MB / 16))
  [ "$MAINT_WORK_MEM" -gt 2048 ] && MAINT_WORK_MEM=2048
  [ "$MAINT_WORK_MEM" -lt 64 ] && MAINT_WORK_MEM=64
  WAL_BUFFERS=$((SHARED_BUFFERS * 3 / 100))
  [ "$WAL_BUFFERS" -gt 16 ] && WAL_BUFFERS=16
  [ "$WAL_BUFFERS" -lt 4 ] && WAL_BUFFERS=4

  # Parallelismo (dimensionato sui core)
  MAX_WORKER_PROCESSES=$CORES
  [ "$MAX_WORKER_PROCESSES" -lt 8 ] && MAX_WORKER_PROCESSES=8
  MAX_PARALLEL_WORKERS=$CORES
  MAX_PARALLEL_PER_GATHER=$((CORES / 2))
  [ "$MAX_PARALLEL_PER_GATHER" -lt 1 ] && MAX_PARALLEL_PER_GATHER=1
  [ "$MAX_PARALLEL_PER_GATHER" -gt 4 ] && MAX_PARALLEL_PER_GATHER=4
  MAX_PARALLEL_MAINT=$((CORES / 2))
  [ "$MAX_PARALLEL_MAINT" -lt 1 ] && MAX_PARALLEL_MAINT=1
  [ "$MAX_PARALLEL_MAINT" -gt 4 ] && MAX_PARALLEL_MAINT=4

  # work_mem = (RAM - shared_buffers) / (max_connections*3) / parallel_per_gather
  WORK_MEM_MB=$(( (RAM_MB - SHARED_BUFFERS) / (MAX_CONN * 3 * MAX_PARALLEL_PER_GATHER) ))
  [ "$WORK_MEM_MB" -lt 4 ] && WORK_MEM_MB=4

  # WAL: più ampio su macchine con molta RAM
  if [ "$RAM_MB" -ge 16384 ]; then MIN_WAL=2GB; MAX_WAL=8GB; else MIN_WAL=1GB; MAX_WAL=4GB; fi

  # Autovacuum workers in base ai core
  AV_WORKERS=$((CORES / 2))
  [ "$AV_WORKERS" -lt 3 ] && AV_WORKERS=3
  [ "$AV_WORKERS" -gt 8 ] && AV_WORKERS=8

  cat > "$conf_file" <<EOF
#-----------------------------------------------------------------------------
# Tuning Zucchetti (AGO / Presenze) - generato DINAMICAMENTE in base all'hardware
# RAM rilevata: ${RAM_MB} MB   |   vCPU rilevate: ${CORES}
# Profilo: OLTP/web (PGTune) + parallelismo dinamico + compat applicativa Zucchetti
#-----------------------------------------------------------------------------

# --- Connessioni ---
max_connections = ${MAX_CONN}

# --- Memoria (dimensionata sulla RAM) ---
shared_buffers = ${SHARED_BUFFERS}MB
effective_cache_size = ${EFFECTIVE_CACHE}MB
maintenance_work_mem = ${MAINT_WORK_MEM}MB
work_mem = ${WORK_MEM_MB}MB
wal_buffers = ${WAL_BUFFERS}MB

# --- Pianificatore (storage SSD) ---
random_page_cost = 1.1
effective_io_concurrency = 200
default_statistics_target = 1000

# --- Parallelismo (dimensionato sui core) ---
max_worker_processes = ${MAX_WORKER_PROCESSES}
max_parallel_workers = ${MAX_PARALLEL_WORKERS}
max_parallel_workers_per_gather = ${MAX_PARALLEL_PER_GATHER}
max_parallel_maintenance_workers = ${MAX_PARALLEL_MAINT}

# --- WAL / Checkpoint ---
checkpoint_completion_target = 0.9
min_wal_size = ${MIN_WAL}
max_wal_size = ${MAX_WAL}
wal_compression = on

# --- Compatibilita' applicativa Zucchetti (AGO) ---
escape_string_warning = on
standard_conforming_strings = off
max_locks_per_transaction = 1024

# --- OLTP: query transazionali brevi (AGO / Presenze) ---
jit = off

# --- Resilienza connessioni su VPN ZeroTier (rileva connessioni morte) ---
tcp_keepalives_idle = 60
tcp_keepalives_interval = 10
tcp_keepalives_count = 6

# --- Logging ---
log_destination = 'stderr'
logging_collector = on
log_filename = 'postgresql-%Y-%m-%d_%H%M%S.log'
log_rotation_age = 1d
log_rotation_size = 100MB

# --- Autovacuum (più reattivo per workload OLTP Zucchetti) ---
autovacuum = on
autovacuum_max_workers = ${AV_WORKERS}
autovacuum_naptime = 5s
autovacuum_vacuum_scale_factor = 0.1
autovacuum_analyze_scale_factor = 0.05
autovacuum_vacuum_cost_delay = 2ms
autovacuum_vacuum_cost_limit = 1000
EOF
  chown postgres:postgres "$conf_file"
  chmod 640 "$conf_file"
}

# Query statistics used to tune PostgreSQL and the application queries.
# Kept apart from the hardware tuning file so it can be changed without touching it.
# log_analyze stays off: it would time every statement, not only the slow ones.
generate_observability_conf() {
  local conf_dir="$1"
  mkdir -p "$conf_dir/conf.d"
  # Debian's postgresql.conf already has include_dir = 'conf.d'; add it if someone removed it
  grep -Eq "^include_dir[[:space:]]*=[[:space:]]*'conf.d'" "$conf_dir/postgresql.conf" \
    || echo "include_dir = 'conf.d'" >> "$conf_dir/postgresql.conf"
  cat > "$conf_dir/conf.d/observability.conf" <<'EOF'
# Query statistics for tuning (install_postgres.sh 1.03). Changing the libraries needs a restart.
shared_preload_libraries = 'pg_stat_statements,auto_explain'

pg_stat_statements.max = 10000
pg_stat_statements.track = top
pg_stat_statements.track_utility = off
pg_stat_statements.save = on
track_io_timing = on

# slow statements and their estimated plans
log_min_duration_statement = 5000
auto_explain.log_min_duration = 5000
auto_explain.log_analyze = off
auto_explain.log_format = text
auto_explain.log_nested_statements = on
EOF
  chown postgres:postgres "$conf_dir/conf.d/observability.conf"
  chmod 644 "$conf_dir/conf.d/observability.conf"
}

configure_timezone_and_ssh() {
  show_info "Sistema" "Configurazione timezone ${TIMEZONE} e accesso SSH root/password..."
  if [ -f "/usr/share/zoneinfo/${TIMEZONE}" ]; then
    ln -snf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
    echo "${TIMEZONE}" > /etc/timezone
    timedatectl set-timezone "${TIMEZONE}" >/dev/null 2>&1 || true
  fi

  if [ "${ENABLE_ROOT_SSH_PASSWORD}" = "1" ] && [ -f /etc/ssh/sshd_config ]; then
    if grep -Eq '^[#[:space:]]*PermitRootLogin[[:space:]]+' /etc/ssh/sshd_config; then
      sed -ri 's|^[#[:space:]]*PermitRootLogin[[:space:]]+.*|PermitRootLogin yes|' /etc/ssh/sshd_config
    else
      echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
    fi
    if grep -Eq '^[#[:space:]]*PasswordAuthentication[[:space:]]+' /etc/ssh/sshd_config; then
      sed -ri 's|^[#[:space:]]*PasswordAuthentication[[:space:]]+.*|PasswordAuthentication yes|' /etc/ssh/sshd_config
    else
      echo 'PasswordAuthentication yes' >> /etc/ssh/sshd_config
    fi
    systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true
    systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
  fi
}

# Imposta la lingua di sistema della VM su Italiano (it_IT.UTF-8) e genera il
# locale, che servira' anche come collate/ctype del cluster PostgreSQL.
configure_locale() {
  show_info "Lingua Sistema" "Configurazione lingua VM su Italiano (it_IT.UTF-8)..."

  # Assicura che il pacchetto locales sia presente (su immagini minime manca)
  command -v locale-gen >/dev/null 2>&1 || apt install -y locales > /dev/null 2>&1 || show_error "Installazione pacchetto locales fallita"

  # Abilita it_IT.UTF-8 in /etc/locale.gen (decommenta o aggiunge)
  if [ -f /etc/locale.gen ] && grep -Eq '^[#[:space:]]*it_IT\.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
    sed -ri 's|^[#[:space:]]*(it_IT\.UTF-8[[:space:]]+UTF-8)|\1|' /etc/locale.gen
  else
    echo 'it_IT.UTF-8 UTF-8' >> /etc/locale.gen
  fi

  locale-gen > /dev/null 2>&1 || show_error "Generazione del locale it_IT.UTF-8 fallita"

  # Imposta la lingua di default del sistema (persistente)
  update-locale LANG=it_IT.UTF-8 LANGUAGE=it_IT:it > /dev/null 2>&1 || true

  # Esporta per la sessione corrente cosi' i cluster creati ora ereditano la locale
  export LANG=it_IT.UTF-8 LANGUAGE=it_IT:it LC_ALL=it_IT.UTF-8
}

# Funzione per ottenere la versione di PostgreSQL da installare
get_postgres_version() {
  if [ -n "${POSTGRES_VERSION}" ]; then
    case "${POSTGRES_VERSION}" in
      16|18) echo "${POSTGRES_VERSION}"; return ;;
      *) show_error "POSTGRES_VERSION deve essere 16 o 18." ;;
    esac
  fi
  if [ "$UNATTENDED" = "1" ] || [ ! -t 2 ]; then
    echo "16"
    return
  fi
  local PG_VERSION
  PG_VERSION=$(whiptail --title "Versione PostgreSQL" --menu \
    "Seleziona la versione di PostgreSQL da installare:" 20 80 10 \
    "16" "PostgreSQL 16" \
    "18" "PostgreSQL 18" 3>&1 1>&2 2>&3)

  if [ $? -ne 0 ]; then
    show_error "Installazione annullata dall'utente."
  fi

  echo "$PG_VERSION"
}

# Funzione per ottenere il data directory PostgreSQL
get_postgres_datadir() {
  local version="$1"
  local default_dir="/zucchetti/PostgreSQL/${version}/data"
  local alt_dir="/metriks/PostgreSQL/${version}/data"
  local DATA_DIR

  if [ -n "${POSTGRES_DATA_DIR}" ]; then
    DATA_DIR="${POSTGRES_DATA_DIR}"
  elif [ "$UNATTENDED" = "1" ] || [ ! -t 2 ]; then
    DATA_DIR="${default_dir}"
  else
  DATA_DIR=$(whiptail --title "Data Directory PostgreSQL" --inputbox \
"Inserisci il data directory COMPLETO per PostgreSQL ${version}.

Esempi:
- ${default_dir}
- ${alt_dir}

Nota:
- inserisci il percorso assoluto della cartella dati
- il percorso può essere personalizzato
- se premi Invio senza modificare, verrà usato l'esempio predefinito" 18 90 "${default_dir}" 3>&1 1>&2 2>&3)

  if [ $? -ne 0 ]; then
    show_error "Installazione annullata dall'utente durante la scelta del data directory."
  fi
  fi

  DATA_DIR="$(echo "$DATA_DIR" | xargs)"

  [ -n "$DATA_DIR" ] || show_error "Il data directory non può essere vuoto."
  [[ "$DATA_DIR" = /* ]] || show_error "Il data directory deve essere un percorso assoluto."
  [ "$DATA_DIR" != "/" ] || show_error "Il data directory non può essere '/'."

  echo "$DATA_DIR"
}

# Funzione per stampare i log in caso di errore
print_pg_logs() {
  show_info "Diagnostica" "Stampa dei log per diagnostica..."
  echo "=== Ultimi log di sistema ==="
  journalctl -u postgresql@"${PG_VERSION}-main" -n 20 --since "5 minutes ago" || true
  echo -e "\n=== Contenuto log PostgreSQL ==="
  if [ -d "/var/log/postgresql" ]; then
    ls -la /var/log/postgresql/
  fi
  echo -e "\n=== Ultimo errore dal log principale ==="
  if [ -f "/var/log/postgresql/postgresql-${PG_VERSION}-main.log" ]; then
    grep -i "error" "/var/log/postgresql/postgresql-${PG_VERSION}-main.log" | tail -n 10 || true
  fi
}

# Funzione principale
# prepara_password chiede utente e password del pannello (se DL_UTENTE / DL_PASSWORD sono
# vuoti) e scarica la password dell'utente postgres, PRIMA di toccare la macchina: scoprirle
# sbagliate a meta' installazione lascerebbe un PostgreSQL senza password.
#
# Stava scritta in chiaro in questo script, che e' pubblico. Ora sta solo sul pannello, in
# /scripts/postgres/postgres.properties (POSTGRES_PASSWORD=...), dietro le stesse credenziali
# dei file di install_tomcat.sh. Il secondo fattore non serve: quella porta apre solo questi file.
prepara_password() {
  if [ -z "$DL_UTENTE" ] || [ -z "$DL_PASSWORD" ]; then
    echo
    echo "Per la password dell'utente postgres servono UTENTE E PASSWORD del pannello"
    echo "updates.poloinformatico.it, di un utente col permesso \"Scaricare i file degli installer\"."
    echo "Se non ce l'hai, chiedi a Polo Informatico l'utente dedicato ai download."
  fi
  if [ -z "$DL_UTENTE" ]; then
    read -r -p "Utente del pannello updates: " DL_UTENTE || DL_UTENTE=""
  fi
  if [ -z "$DL_PASSWORD" ]; then
    read -r -s -p "Password: " DL_PASSWORD || DL_PASSWORD=""
    echo
  fi
  if [ -z "$DL_UTENTE" ] || [ -z "$DL_PASSWORD" ]; then
    echo "Utente o password non indicati: senza non si installa PostgreSQL."
    exit 1
  fi
  command -v wget >/dev/null 2>&1 || { apt update -y >/dev/null 2>&1; apt install -y wget >/dev/null 2>&1; }
  DL_WGETRC="$(mktemp)"
  chmod 600 "$DL_WGETRC"
  printf 'http_user = %s\nhttp_password = %s\nauth_no_challenge = on\n' "$DL_UTENTE" "$DL_PASSWORD" > "$DL_WGETRC"
  local conf rc
  conf="$(mktemp)"
  chmod 600 "$conf"
  rc=0
  WGETRC="$DL_WGETRC" wget -qO "$conf" "$PG_CONF_URL/postgres.properties" || rc=$?
  case $rc in
    0) ;;
    6)
      # 6 = autenticazione rifiutata (il pannello non dice se e' sbagliata la password o se
      # manca il permesso)
      rm -f "$conf"
      echo "Accesso rifiutato per l'utente $DL_UTENTE: controlla utente e password del pannello"
      echo "updates e che l'utente abbia il permesso \"Scaricare i file degli installer\"."
      echo "Dopo troppi errori il pannello fa aspettare."
      exit 1 ;;
    *)
      rm -f "$conf"
      echo "updates.poloinformatico.it non raggiungibile da questa macchina (porta 443), oppure"
      echo "troppi tentativi sbagliati: controlla rete, DNS e proxy, aspetta qualche minuto e rilancia."
      exit 1 ;;
  esac
  POSTGRES_PASSWORD="$(grep -m1 '^POSTGRES_PASSWORD=' "$conf" | cut -d= -f2- | tr -d '\r')"
  rm -f "$conf"
  if [ -z "$POSTGRES_PASSWORD" ]; then
    echo "Il file scaricato non contiene POSTGRES_PASSWORD: avvisa Polo Informatico."
    exit 1
  fi
  echo "Password di postgres scaricata dal pannello ($DL_UTENTE)."
}

main() {
  prepara_password

  # Verifica e installazione di whiptail
  if ! command -v whiptail &> /dev/null; then
    apt update -y > /dev/null 2>&1
    apt install -y whiptail > /dev/null 2>&1 || show_error "Installazione di whiptail fallita"
  fi

  # Selezione versione PostgreSQL
  PG_VERSION=$(get_postgres_version)

  # Scelta interattiva data directory
  DATA_DIR=$(get_postgres_datadir "$PG_VERSION")
  PG_BASE_DIR="$(dirname "$DATA_DIR")"
  CONF_DIR="/etc/postgresql/${PG_VERSION}/main"
  BACKUP_SCRIPT="${PG_BASE_DIR}/backup.sh"
  BACKUP_DIR="${PG_BASE_DIR}/backup"

  # Inizio configurazione
  show_info "Configurazione" "Inizio configurazione PostgreSQL ${PG_VERSION}"
  show_info "Data Directory" "Verrà utilizzato il data directory:\n${DATA_DIR}"

  # 1. Creazione directory necessarie
  show_info "Creazione Directory" "Creazione delle directory necessarie..."
  mkdir -p "${DATA_DIR}" 2>/dev/null
  mkdir -p "${BACKUP_DIR}"
  mkdir -p "$(dirname "${BACKUP_SCRIPT}")"

  # 2. Installazione pacchetti necessari
  show_info "Installazione Pacchetti" "Installazione dei pacchetti richiesti..."
  apt update -y > /dev/null 2>&1 || show_error "Aggiornamento del sistema fallito"
  apt install -y sudo rsync curl gnupg cron lsb-release gzip cloud-utils ncdu net-tools locales postgresql-common postgresql-client-common tzdata openssh-server > /dev/null 2>&1 || show_error "Installazione pacchetti di base fallita"
  configure_timezone_and_ssh
  configure_locale

  # 3. Aggiunta repository PostgreSQL ufficiale
  show_info "Repository PostgreSQL" "Aggiunta del repository ufficiale..."
  DISTRO_CODENAME=$(lsb_release -cs)
  echo "deb http://apt.postgresql.org/pub/repos/apt ${DISTRO_CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list || show_error "Impossibile creare il file sources.list.d/pgdg.list"

  # Scaricamento e installazione chiave GPG
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/postgresql.gpg > /dev/null 2>&1 || show_error "Impossibile importare la chiave GPG di PostgreSQL"

  # Aggiornamento pacchetti dopo aggiunta repository
  apt update -y > /dev/null 2>&1 || show_error "Aggiornamento del sistema dopo aggiunta repository fallito"

  # 4. Installazione PostgreSQL
  show_info "Installazione PostgreSQL" "Installazione di PostgreSQL ${PG_VERSION}..."
  apt install -y postgresql-${PG_VERSION} > /dev/null 2>&1 || show_error "Installazione di PostgreSQL ${PG_VERSION} fallita"
  systemctl enable postgresql > /dev/null 2>&1 || true

  # Forza la locale italiana sul cluster: collate/ctype = it_IT.UTF-8.
  # L'installazione del pacchetto crea un cluster "main" con la locale di
  # sistema; su installazione pulita (nessun dato) lo rimuoviamo e ricreiamo
  # esplicitamente in italiano per garantire collate/ctype corretti.
  show_info "Locale Cluster" "Impostazione collate/ctype del cluster su it_IT.UTF-8..."
  pg_dropcluster "${PG_VERSION}" main --stop > /dev/null 2>&1 || true
  pg_createcluster --locale it_IT.UTF-8 "${PG_VERSION}" main > /dev/null 2>&1 || show_error "Creazione del cluster ${PG_VERSION}/main (it_IT.UTF-8) fallita"

  # 5. Fermare tutti i processi di PostgreSQL
  show_info "Ferma Processi" "Arresto forzato dei processi PostgreSQL..."
  systemctl stop postgresql@"${PG_VERSION}-main" || true

  # Termina eventuali processi residui
  if pgrep -u postgres > /dev/null; then
    show_info "Uccidi Processi" "Uccisione processi PostgreSQL residui..."
    pkill -u postgres -f "postmaster" || true
    pkill -u postgres -f "postgres" || true
    sleep 3
  fi

  # 6. Modifica home directory utente postgres
  show_info "Configurazione Utente" "Aggiornamento home directory utente postgres..."
  if ! id "postgres" &>/dev/null; then
    show_error "Utente 'postgres' non trovato. Verifica l'installazione di PostgreSQL."
  fi

  if pgrep -u postgres > /dev/null; then
    show_error "Ci sono ancora processi attivi dell'utente 'postgres'. Riprovare dopo averli terminati manualmente."
  fi

  # Modifica home directory
  usermod -d "${PG_BASE_DIR}" postgres || show_error "Fallita modifica home directory utente postgres"

  # 7. Spostamento dati PostgreSQL
  show_info "Spostamento Dati" "Spostamento dei dati in ${DATA_DIR}..."
  systemctl stop postgresql@"${PG_VERSION}-main" || true

  if [ -d "/var/lib/postgresql/${PG_VERSION}/main" ] && [ "$(readlink -f /var/lib/postgresql/${PG_VERSION}/main 2>/dev/null)" != "${DATA_DIR}" ]; then
    rsync -a /var/lib/postgresql/${PG_VERSION}/main/ "${DATA_DIR}/" > /dev/null 2>&1 || show_error "Copia dei dati PostgreSQL fallita"
  elif [ ! -f "${DATA_DIR}/PG_VERSION" ]; then
    sudo -u postgres /usr/lib/postgresql/${PG_VERSION}/bin/initdb --locale=it_IT.UTF-8 -D "${DATA_DIR}" > /dev/null 2>&1 || show_error "Initdb del nuovo data directory fallito"
  fi

  # Garantire che la directory appartenga a postgres
  chown -R postgres:postgres "${DATA_DIR}"
  chmod 700 "${DATA_DIR}"

  # Rimozione eventuale directory o symlink esistente
  rm -rf /var/lib/postgresql/${PG_VERSION}/main

  # Creazione symlink per il data directory (critico per systemd)
  ln -s "${DATA_DIR}" "/var/lib/postgresql/${PG_VERSION}/main"
  chown -h postgres:postgres "/var/lib/postgresql/${PG_VERSION}/main"

  # Modifica il file di configurazione per il nuovo path
  set_postgresql_conf "data_directory" "'${DATA_DIR}'" "${CONF_DIR}/postgresql.conf"

  # 8. Configurazione directory runtime e log
  show_info "Directory Runtime" "Creazione directory per socket e PID..."

  # Creazione directory /run/postgresql
  mkdir -p /run/postgresql
  chown postgres:postgres /run/postgresql
  chmod 755 /run/postgresql

  # Rimozione file di lock residui
  find "${DATA_DIR}" -name postmaster.pid -exec rm -f {} \; 2>/dev/null || true

  # 9. Configurazione systemd per PostgreSQL
  show_info "Configurazione systemd" "Aggiornamento configurazione systemd..."

  # Creazione directory per override
  mkdir -p /etc/systemd/system/postgresql@.service.d/

  # File di override per systemd
  cat > /etc/systemd/system/postgresql@.service.d/override.conf <<EOF
[Service]
Environment=PGDATA=${DATA_DIR}
ExecStartPre=/bin/mkdir -p /run/postgresql
ExecStartPre=/bin/chown -R postgres:postgres /run/postgresql
ExecStartPre=/bin/chmod 755 /run/postgresql
EOF

  # Ricarica systemd
  systemctl daemon-reload

  # 10. Configurazione directory log
  show_info "Directory Log" "Configurazione directory log..."
  LOG_DIR="${DATA_DIR}/pg_log"
  mkdir -p "$LOG_DIR"
  chown postgres:postgres "$LOG_DIR"
  chmod 700 "$LOG_DIR"

  # Aggiornamento configurazione log
  set_postgresql_conf "log_directory" "'pg_log'" "${CONF_DIR}/postgresql.conf"
  set_postgresql_conf "logging_collector" "on" "${CONF_DIR}/postgresql.conf"
  set_postgresql_conf "log_destination" "'stderr'" "${CONF_DIR}/postgresql.conf"
  set_postgresql_conf "log_filename" "'postgresql-%Y-%m-%d_%H%M%S.log'" "${CONF_DIR}/postgresql.conf"

  # 11. Configurazione iniziale PostgreSQL
  show_info "Configurazione Iniziale" "Impostazione password utente PostgreSQL..."

  # Backup temporaneo di pg_hba.conf
  cp "${CONF_DIR}/pg_hba.conf" "${CONF_DIR}/pg_hba.conf.bak"

  # Permette accesso locale senza password durante la configurazione
  {
    echo "local all postgres trust"
    cat "${CONF_DIR}/pg_hba.conf.bak"
  } > "${CONF_DIR}/pg_hba.conf"
  rm "${CONF_DIR}/pg_hba.conf.bak"

  # Avvia PostgreSQL per la configurazione iniziale
  show_info "Avvio Temporaneo" "Avvio temporaneo di PostgreSQL per configurazione..."
  systemctl start postgresql@"${PG_VERSION}-main" || {
    echo "=== Diagnostica ==="
    echo "- Esiste /run/postgresql? $(test -d /run/postgresql && echo Sì || echo No)"
    echo "- Permesso /run/postgresql: $(ls -ld /run/postgresql 2>/dev/null)"
    echo "- Esiste ${DATA_DIR}? $(test -d "${DATA_DIR}" && echo Sì || echo No)"
    echo "- Permesso ${DATA_DIR}: $(ls -ld "${DATA_DIR}" 2>/dev/null)"
    echo "- File postmaster.pid esistente? $(find "${DATA_DIR}" -name postmaster.pid 2>/dev/null)"
    echo "- File postgresql-${PG_VERSION}-main.log esistente? $(find /var/log/postgresql -name 'postgresql-'${PG_VERSION}'-main.log' 2>/dev/null)"

    print_pg_logs
    show_error "Impossibile avviare il servizio PostgreSQL. Controllare i log sopra riportati."
  }

  # Imposta la password scaricata dal pannello. Passa a psql dall'input standard: sulla riga
  # di comando sarebbe visibile con ps. Gli apici nella password vanno raddoppiati per SQL.
  printf "ALTER USER postgres WITH PASSWORD '%s';\n" "$(printf '%s' "$POSTGRES_PASSWORD" | sed "s/'/''/g")" \
    | sudo -u postgres psql -q > /dev/null 2>&1 || show_error "Impossibile impostare la password di PostgreSQL"

  # Ferma PostgreSQL prima di applicare la configurazione finale
  systemctl stop postgresql@"${PG_VERSION}-main" || true

  # 12. pg_hba.conf finale: file pulito (solo intestazione colonne), md5 ovunque
  # — postgres locale compreso — e autorizzazione automatica delle sottoreti
  # LAN locale e VPN ZeroTier rilevate sulla macchina.
  show_info "Aggiornamento pg_hba.conf" "Generazione pg_hba.conf pulito (md5, sottoreti LAN/ZeroTier rilevate)..."
  generate_pg_hba "${CONF_DIR}/pg_hba.conf"
  set_postgresql_conf "listen_addresses" "'*'" "${CONF_DIR}/postgresql.conf"

  # 13. Tuning Zucchetti dinamico (memoria + parallelismo) calcolato su RAM/vCPU
  if [ "$PG_VERSION" = "16" ] || [ "$PG_VERSION" = "18" ]; then
    show_info "Tuning PostgreSQL" "Generazione tuning dinamico (RAM/vCPU) per AGO/Presenze..."
    set_postgresql_conf "include_if_exists" "'zucchetti.conf'" "${CONF_DIR}/postgresql.conf"
    generate_zucchetti_conf "${CONF_DIR}/zucchetti.conf"
  fi

  # 13b. Query statistics (pg_stat_statements, auto_explain): loaded at the start below
  if [ "$OBSERVABILITY" = "1" ]; then
    show_info "Statistiche query" "pg_stat_statements e auto_explain in conf.d/observability.conf..."
    generate_observability_conf "${CONF_DIR}"
  fi

  # 14. Riavvio servizio PostgreSQL
  show_info "Avvio Servizio" "Avvio definitivo del servizio PostgreSQL..."

  # Pulizia socket PostgreSQL (in caso di residui)
  rm -rf /var/run/postgresql/${PG_VERSION}-main
  mkdir -p /var/run/postgresql/${PG_VERSION}-main
  chown -R postgres:postgres /var/run/postgresql/${PG_VERSION}-main

  # Avvio del servizio
  systemctl daemon-reexec
  systemctl start postgresql@"${PG_VERSION}-main" || {
    echo "=== Diagnostica ==="
    echo "- Esiste /run/postgresql? $(test -d /run/postgresql && echo Sì || echo No)"
    echo "- Permesso /run/postgresql: $(ls -ld /run/postgresql 2>/dev/null)"
    echo "- Esiste la directory dati? $(test -d "${DATA_DIR}" && echo Sì || echo No)"
    echo "- Permesso directory dati: $(ls -ld "${DATA_DIR}" 2>/dev/null)"
    echo "- File postmaster.pid esistente? $(find "${DATA_DIR}" -name postmaster.pid 2>/dev/null)"
    echo "- File log esistente? $(find /var/log/postgresql -name 'postgresql-'${PG_VERSION}'-main.log' 2>/dev/null)"

    print_pg_logs
    show_error "Impossibile avviare il servizio PostgreSQL. Controllare i log e le informazioni sopra riportate."
  }

  # 14b. pg_stat_statements views: in db postgres (statistics are cluster-wide) and in
  # template1, so every database created from template1 has the extension already.
  if [ "$OBSERVABILITY" = "1" ]; then
    for i in $(seq 1 30); do pg_isready -q -h 127.0.0.1 && break; sleep 1; done
    for db in postgres template1; do
      PGPASSWORD="$POSTGRES_PASSWORD" psql -h 127.0.0.1 -U postgres -d "$db" -qc \
        "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" > /dev/null 2>&1 \
        || echo "ATTENZIONE: CREATE EXTENSION pg_stat_statements fallito in $db"
    done
  fi

  # 15. Installazione script esterni
  show_info "Script Esterni" "Download e configurazione degli script richiesti..."

  # disk-tools: one script for "expand-disk" (hot disk growth) and "rename-vg" (live VG rename).
  # Convenience tools: PostgreSQL is already installed and running here, so a failed
  # download is reported and the installation goes on.
  DISK_TOOLS_URL="https://updates.poloinformatico.it/scripts/disk-tools.sh"
  DISK_TOOLS_LOCAL="/usr/local/sbin/disk-tools"
  if curl -fsSL "$DISK_TOOLS_URL" -o "$DISK_TOOLS_LOCAL"; then
    chmod 755 "$DISK_TOOLS_LOCAL"
    ln -sf "$DISK_TOOLS_LOCAL" /usr/local/bin/expand-disk
    ln -sf "$DISK_TOOLS_LOCAL" /usr/local/bin/rename-vg
    # copies left by installers <= 1.02
    rm -f /etc/expand_disk.sh /etc/rename-vg.sh
  else
    echo "ATTENZIONE: download di disk-tools.sh non riuscito ($DISK_TOOLS_URL): comandi expand-disk e rename-vg non installati." >&2
  fi

  # 16. Configurazione messaggio di benvenuto
  show_info "Messaggio Login" "Configurazione messaggio iniziale..."

  cat > /etc/profile.d/custom_commands.sh <<'EOF'
#!/bin/bash
# Mostra informazioni sugli script disponibili
if [ -t 1 ]; then
  echo -e "\n\033[1;32mComandi disponibili:\033[0m"
  echo "--------------------"
  echo -e "\033[1;34mrename-vg\033[0m\t- Rinomina a caldo il volume group LVM (disk-tools)"
  echo -e "\033[1;34mexpand-disk\033[0m\t- Allarga a caldo il filesystem dopo aver allargato il disco (disk-tools)"
  echo -e "\nPer maggiori informazioni: \033[1mman <comando>\033[0m\n"
fi
EOF

  chmod +x /etc/profile.d/custom_commands.sh

  # 17. Configurazione backup automatico
  show_info "Backup Automatico" "Configurazione del backup giornaliero..."

  cat > "$BACKUP_SCRIPT" <<EOF
#!/bin/bash
NOW=\$(date +%d-%m-%Y)
backup_dir="${BACKUP_DIR}"

mkdir -p "\$backup_dir" > /dev/null 2>&1
chmod 700 "\$backup_dir"

find "\$backup_dir" -name 'bk_*.backup.gz' -mtime +5 -exec rm -f {} \;

# la password sta in /root/.pgpass (600), non qui
pg_dumpall -U postgres -h 127.0.0.1 -c -f "\$backup_dir/bk_\${NOW}.backup" > /tmp/pgdump.log 2>&1

gzip -9 "\$backup_dir/bk_\${NOW}.backup"
EOF

  chmod 700 "$BACKUP_SCRIPT"

  # Password per il backup: /root/.pgpass, leggibile solo da root. Nel formato di libpq ":" e
  # "\" vanno protetti con la barra rovesciata.
  touch /root/.pgpass && chmod 600 /root/.pgpass
  sed -i '/^127\.0\.0\.1:5432:\*:postgres:/d' /root/.pgpass
  printf '127.0.0.1:5432:*:postgres:%s\n' "$(printf '%s' "$POSTGRES_PASSWORD" | sed -e 's/\\/\\\\/g' -e 's/:/\\:/g')" >> /root/.pgpass

  # Aggiunta programmazione in /etc/crontab
  if ! grep -qF "$BACKUP_SCRIPT" /etc/crontab; then
    echo "30 4 * * * root $BACKUP_SCRIPT" >> /etc/crontab
  fi

  # 18. Messaggio finale
  show_info "Completato" "Configurazione completata con successo!"
  if [ "$UNATTENDED" != "1" ] && [ -t 1 ] && command -v whiptail >/dev/null 2>&1; then
    whiptail --title "Completato" --msgbox "Configurazione completata con successo!\n\nPostgreSQL ${PG_VERSION} è stato configurato e avviato.\n\nData directory:\n${DATA_DIR}\n\nComandi per i dischi, a caldo e senza riavvio:
- expand-disk (allarga il filesystem)
- rename-vg (rinomina il volume group)
entrambi in /usr/local/sbin/disk-tools.\n\nIl backup giornaliero è stato programmato in /etc/crontab e verrà eseguito ogni giorno alle 04:30.\nCartella backup:\n${BACKUP_DIR}" 22 90 1
  fi
}

# Esecuzione principale
main
