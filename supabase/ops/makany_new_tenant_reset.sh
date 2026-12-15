#!/bin/bash
# Makany, new tenant: full archive of the old owner's data first (kept, never auto-deleted), then the reset.
# To look at the old data later (a separate database, the live one is not touched):
#   sudo -u postgres createdb -p 5433 motionpos_owner1
#   sudo -u postgres pg_restore -p 5433 -d motionpos_owner1 /var/backups/motionpos/archive/<the file>
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
ARCH=/var/backups/motionpos/archive
mkdir -p "$ARCH"
chown postgres "$ARCH"
chmod 700 "$ARCH"
BK="$ARCH/makany_owner1_until_$(date +%F_%H%M).dump"
sudo -u postgres /usr/lib/postgresql/17/bin/pg_dump -p 5433 -Fc motionpos > "$BK"
chmod 600 "$BK"
# the archive must be readable before anything is deleted
sudo -u postgres /usr/lib/postgresql/17/bin/pg_restore --list "$BK" > /dev/null
echo "[OK]   Archive of the old data: $BK ($(du -h "$BK" | cut -f1))"
sudo -u postgres psql -X -p 5433 -d motionpos < "$DIR/makany_new_tenant_reset.sql"
