#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
uso='Uso: respaldo_logico.sh <nodo|todos> [--esquema nombre | --listar]'
(( $# == 1 || $# == 2 || $# == 3 )) || error "$uso"
seleccionar "$1"
esquema=
case ${2:-} in
  '') (( $# == 1 )) || error "$uso";;
  --listar) (( $# == 2 )) || error "$uso"; for n in "${SELECCION[@]}"; do info "$n"; listar "$n" logicos; done; exit 0;;
  --esquema) (( $# == 3 )) && [[ $3 =~ ^[a-z_][a-z_0-9]{0,62}$ ]] || error "$uso"; esquema=$3;;
  *) error "$uso";;
esac

if [[ -n $esquema ]]; then
  for n in "${SELECCION[@]}"; do
    [[ $(sql "$n" "SELECT to_regnamespace('$esquema') IS NOT NULL") == t ]] ||
      error "El esquema $esquema no existe en pg-$n"
  done
fi

for n in "${SELECCION[@]}"; do
  id=$(docker exec -i "pg-$n" bash -se -- "$n" "$esquema" <<'BASH'
set -euo pipefail
umask 077
export PGCONNECT_TIMEOUT=5
n=$1 esquema=$2
inicio=$(date -u +%FT%TZ)
mkdir -p /backups/logicos
dest=$(mktemp -d "/backups/logicos/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX.partial")
args=()
tipo=base
if [[ -n $esquema ]]; then
  tipo=esquema
  args=(--strict-names --schema="$esquema")
  case $esquema in
    cartago|sanjose|sancarlos|alajuela|limon|auth) args+=(--schema=sig --schema=public);;
    sig) args+=(--schema=public);;
    public) args+=(--schema=sig);;
    capas) args+=(--schema=sig --schema=public --schema=cartago --schema=sanjose --schema=sancarlos --schema=alajuela --schema=limon);;
  esac
fi
pg_dump -w -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --lock-wait-timeout=10s "${args[@]}" -f "$dest/base.dump"
pg_dumpall -w -U "$POSTGRES_USER" -l "$POSTGRES_DB" --globals-only -f "$dest/globales.sql"
pg_restore --list "$dest/base.dump" >/dev/null
cd "$dest"
sha256sum base.dump globales.sql > SHA256SUMS
bytes=$(stat -c%s base.dump globales.sql | awk '{s+=$1} END {print s}')
printf '%s\n' "formato=1" "nodo=$n" "base=$POSTGRES_DB" "tipo=$tipo" "esquema=$esquema" \
  "inicio=$inicio" "fin=$(date -u +%FT%TZ)" "version=$(psql -XAtq -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c 'SHOW server_version')" \
  'estado=verificado' "bytes=$bytes" 'archivos=base.dump,globales.sql,SHA256SUMS' > manifiesto
mv -T -n -- "$dest" "${dest%.partial}"
[[ ! -d $dest ]]
basename "${dest%.partial}"
BASH
)
  printf '%s %s\n' "$n" "$id"
done
