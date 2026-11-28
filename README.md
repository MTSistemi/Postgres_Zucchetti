# Postgres_Zucchetti

PostgreSQL 16 / 18 installer for Debian, tuned for Zucchetti AGO / Presenze
(Infinity) databases. It is a mirror of the script published at
`https://updates.poloinformatico.it/scripts/install_postgres.sh`.

## Usage

Interactive:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/MTSistemi/Postgres_Zucchetti/main/install_postgres.sh)"
```

Unattended:

```bash
DL_UTENTE=... DL_PASSWORD=... UNATTENDED=1 POSTGRES_VERSION=18 \
POSTGRES_DATA_DIR=/zucchetti/PostgreSQL/18/data bash install_postgres.sh
```

The password of the `postgres` user is not in the script: it is downloaded from
the updates.poloinformatico.it panel, so `DL_UTENTE` / `DL_PASSWORD` (panel
credentials) are required. When empty, the script asks for them.

## What it does

- PGDG repository, PostgreSQL 16 or 18, it_IT.UTF-8 locale and cluster collation.
- Memory and parallelism tuning computed from RAM and CPU cores.
- Clean `pg_hba.conf` (md5) with the directly connected LAN / ZeroTier subnets.
- Query statistics: `pg_stat_statements` and `auto_explain` in
  `conf.d/observability.conf`, `track_io_timing`, slow statement log >= 5 s
  (`OBSERVABILITY=0` skips this).
- Daily `pg_dump` backup at 04:30 (password read from `/root/.pgpass`).
- `disk-tools` (`expand-disk`, `rename-vg`) in `/usr/local/sbin`: grows disks
  and renames the LVM volume group live, without a reboot.

Warning: with `ENABLE_ROOT_SSH_PASSWORD=1` (default) root SSH login with a
password is enabled. Set it to `0` on machines that are not internal-only.

## Versions

The changelog is in the header of `install_postgres.sh`. The previous file name
`install_postgres_v16_v18_interactive.sh` (version 1.00) now just runs the
current `install_postgres.sh`.
