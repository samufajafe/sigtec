#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
uso='Uso: respaldo_fisico.sh <nodo|todos> [--listar | --verificar <id>]'
(( $# >= 1 && $# <= 3 )) || error "$uso"
seleccionar "$1"
case ${2:-} in
  --listar) (( $# == 2 )) || error "$uso"; for n in "${SELECCION[@]}"; do info "$n"; listar "$n" fisicos; done; exit 0;;
  --verificar)
    (( $# == 3 )) && [[ $1 != todos ]] || error "$uso"
    id_valido "$3"
    ;;
  '') (( $# == 1 )) || error "$uso";;
  *) error "$uso";;
esac

if [[ ${2:-} == --verificar ]]; then
  sistema=$(identidad "$1")
  docker exec "pg-$1" bash -ceu '
    cd "/backups/fisicos/$2"
    grep -Fxq "nodo=$1" manifiesto
    grep -Fxq "sistema=$3" manifiesto
    grep -Fxq estado=verificado manifiesto
    diff -u SHA256SUMS <(sha256sum datos/backup_manifest)
    exec pg_verifybackup datos
  ' -- "$1" "$3" "$sistema"
  exit
fi

for n in "${SELECCION[@]}"; do
  sistema=$(identidad "$n")
  [[ $(sql "$n" 'SELECT count(*) FROM pg_tablespace WHERE spcname NOT IN ($$pg_default$$,$$pg_global$$)') == 0 ]] ||
    error "El respaldo físico de pg-$n requiere mapear tablespaces externos"
  id=$(docker exec -i "pg-$n" bash -se -- "$n" "$sistema" <<'BASH'
set -euo pipefail
umask 077
export LC_ALL=C PGCONNECT_TIMEOUT=5
n=$1 sistema=$2
inicio=$(date -u +%FT%TZ)
mkdir -p /backups/fisicos
dest=$(mktemp -d "/backups/fisicos/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX.partial")
# La regla local de replicación permite reutilizar el rol replicador por socket.
timeout 900 pg_basebackup -w -U replicador -Fp -X stream \
  --checkpoint=fast --manifest-checksums=SHA256 -D "$dest/datos"
fin=$(psql -XAtq -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT clock_timestamp()")
pg_verifybackup "$dest/datos" >&2
control=$(pg_controldata "$dest/datos")
[[ $(awk -F ': *' '/^Database system identifier:/ {print $2}' <<<"$control") == "$sistema" ]]
cd "$dest"
sha256sum datos/backup_manifest > SHA256SUMS
tli=$(awk '/^START TIMELINE:/ {print $3}' datos/backup_label)
wal=$(awk '/^START WAL LOCATION:/ {print $4, $6}' datos/backup_label | tr -d ')')
rangos=$(awk '/"Start-LSN"/ {gsub(/^[[:space:]]+|,$/,""); print}' datos/backup_manifest | paste -sd';' -)
[[ $tli =~ ^[1-9][0-9]*$ && -n $wal ]]
printf '%s\n' 'formato=1' "nodo=$n" "base=$POSTGRES_DB" 'tipo=fisico' "sistema=$sistema" \
  "inicio=$inicio" "fin=$fin" "timeline=$tli" "wal_inicio=$wal" "wal_rangos=$rangos" \
  "version=$(pg_config --version)" "bytes=$(du -sb datos | cut -f1)" \
  "usuario=$POSTGRES_USER" "ubicacion=/backups/fisicos/$(basename "${dest%.partial}")/datos" \
  'archivos=datos/backup_manifest,datos/backup_label,SHA256SUMS' 'estado=verificado' > manifiesto
mv -T -n -- "$dest" "${dest%.partial}"
[[ ! -d $dest ]]
basename "${dest%.partial}"
BASH
)
  printf '%s %s\n' "$n" "$id"
done
