#!/usr/bin/env bash
# Funciones compartidas. Las rutas /backups y /wal_archive son del contenedor.
set -euo pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
export LC_ALL=C
umask 077
RAIZ=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CAMPUS=(cartago sanjose sancarlos alajuela limon)
NODOS=(central "${CAMPUS[@]}")
error() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '>> %s\n' "$*" >&2; }
nodo_valido() {
  case ${1:-} in central|cartago|sanjose|sancarlos|alajuela|limon) ;; *) error "Nodo inválido: ${1:-}";; esac
}
seleccionar() {
  SELECCION=("${NODOS[@]}")
  if [[ ${1:-} != todos ]]; then nodo_valido "${1:-}"; SELECCION=("$1"); fi
}
id_valido() { [[ ${1:-} =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{8}$ ]] || error 'Identificador de respaldo inválido'; }
segundos() { [[ ${1:-} =~ ^[1-9][0-9]{0,3}$ ]] || error 'Timeout inválido (1 a 9999 segundos)'; }
pg() {
  local nodo=$1; shift
  docker exec -i "pg-$nodo" bash -c 'export PGCONNECT_TIMEOUT=5 PGOPTIONS="-c statement_timeout=120000 -c lock_timeout=5000"; exec psql -XqAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' -- "$@"
}
sql() { pg "$1" -c "$2" </dev/null; }
identidad() { sql "$1" 'SELECT system_identifier FROM pg_control_system()'; }
montaje() {
  local origen
  origen=$(docker inspect -f "{{range .Mounts}}{{if and (eq .Destination \"$2\") (eq .Type \"bind\")}}{{.Source}}{{end}}{{end}}" "pg-$1")
  [[ -n $origen && $origen != *','* ]] || error "Montaje bind no compatible: pg-$1 $2"
  printf '%s\n' "$origen"
}
imagen() { docker inspect -f '{{.Image}}' "pg-$1"; }
propietario() {
  docker exec "pg-$1" bash -c 'printf "%s\n" "$POSTGRES_USER"'
}
base() { docker exec "pg-$1" bash -c 'printf "%s\n" "$POSTGRES_DB"'; }
salud() {
  local n estado
  for n in "${NODOS[@]}"; do
    estado=$(docker inspect -f '{{.State.Running}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' "pg-$n")
    [[ $estado == 'true|healthy' ]] || error "pg-$n no está en ejecución y healthy ($estado)"
  done
}
listar() {
  docker exec "pg-$1" bash -ceu '
    d="/backups/$1"
    [[ -d $d ]] || exit 0
    for p in "$d"/*/; do
      id=$(basename "$p")
      [[ $id =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{8}$ && -f "$p/manifiesto" ]] || continue
      grep -Fxq estado=verificado "$p/manifiesto" && grep -Fxq "nodo=$2" "$p/manifiesto" || continue
      printf "%s\n" "$id"
    done
  ' -- "$2" "$1"
}
# El id excluye separadores de ruta y se valida antes de construir el montaje.
ruta_respaldo() {
  nodo_valido "$1"; id_valido "$3"
  local origen
  origen=$(montaje "$1" /backups)
  printf '%s/%s/%s\n' "$origen" "$2" "$3"
}
consulta_aislada() {
  local cont=$1 db=$2 usr=$3; shift 3
  docker exec -i "$cont" psql -XqtA -v ON_ERROR_STOP=1 -p 55432 -U "$usr" -d "$db" "$@"
}
