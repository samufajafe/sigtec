#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
laboratorio
origen=$(montaje central /etc/postgresql/archivar_wal.sh)
img=$(imagen central)
docker run --rm -i --network none --user postgres \
  --tmpfs /wal_archive:rw,mode=1777 --mount "type=bind,source=$origen,target=/archivar,readonly" \
  --entrypoint bash "$img" -se <<'BASH'
set -euo pipefail
seg=000000010000000000000001
PGDATA=/tmp/uno; export PGDATA
initdb --no-sync -D "$PGDATA" >/dev/null
printf 'A\n' >/tmp/primero
printf 'B\n' >/tmp/segundo
id() { pg_controldata "$PGDATA" | awk -F ': *' '/^Database system identifier:/ {print $2}'; }
uno=$(id)
bash /archivar /tmp/primero "$seg"
bash /archivar /tmp/primero "$seg"
echo 'PASS archivo duplicado idéntico'
if log=$(bash /archivar /tmp/segundo "$seg" 2>&1); then exit 1; fi
grep -Fq 'WAL distinto con el mismo nombre' <<<"$log"
cmp "/wal_archive/$uno/$seg" /tmp/primero
echo 'PASS archivo conflictivo rechazado y original preservado'
PGDATA=/tmp/dos
initdb --no-sync -D "$PGDATA" >/dev/null
dos=$(id); [[ $dos != "$uno" ]]
bash /archivar /tmp/segundo "$seg"
cmp "/wal_archive/$uno/$seg" /tmp/primero
cmp "/wal_archive/$dos/$seg" /tmp/segundo
echo 'PASS mismo nombre WAL separado por identidad de clúster'
echo 'TOTAL PASS=3 FAIL=0'
BASH
