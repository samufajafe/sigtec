#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../respaldos/comun.sh"
RESP="$RAIZ/scripts/respaldos"
PRUEBAS="$RAIZ/scripts/pruebas"
OK=0 FAIL=0
pass() { printf 'PASS %s\n' "$*"; OK=$((OK + 1)); }
fail() { printf 'FAIL %s\n' "$*" >&2; FAIL=$((FAIL + 1)); }
# Las funciones usadas como predicados verifican explícitamente sus comandos.
# Bash suspende errexit en todo el cuerpo de una función evaluada por "if".
prueba() { local descripcion=$1; shift; if "$@"; then pass "$descripcion"; else fail "$descripcion"; fi; }
rechaza() { if "$@"; then return 1; else return 0; fi; }
rechaza_con() {
  local patron=$1 salida
  shift
  if salida=$("$@" 2>&1); then printf '%s\n' "$salida"; return 1; fi
  printf '%s\n' "$salida"
  grep -Fq -- "$patron" <<<"$salida"
}
iguales() { [[ $1 == "$2" ]]; }
resultado() { printf 'TOTAL PASS=%s FAIL=%s\n' "$OK" "$FAIL"; (( FAIL == 0 )); }
laboratorio() {
  local n exceptuado=${1:-} volumen
  for n in "${NODOS[@]}"; do
    [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "pg-$n") == sigtec-respaldos-lab ]] ||
      error "pg-$n no pertenece al laboratorio sigtec-respaldos-lab"
    [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "pg-$n") == "pg-$n" ]] ||
      error "Servicio Compose inesperado: pg-$n"
    volumen=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' "pg-$n")
    [[ -n $volumen && $(docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$volumen") == sigtec-respaldos-lab ]] ||
      error "Volumen operativo ajeno al laboratorio: pg-$n"
    if [[ $n != "$exceptuado" ]]; then
      [[ $(docker inspect -f '{{.State.Running}}|{{.State.Health.Status}}' "pg-$n") == 'true|healthy' ]] ||
        error "Nodo de laboratorio no disponible: pg-$n"
    fi
  done
  [[ $(docker network inspect --format '{{index .Labels "com.docker.compose.project"}}' sigtec_net) == sigtec-respaldos-lab ]] ||
    error 'La red SIG-TEC no pertenece al laboratorio'
}
ident_prueba() { docker exec pg-central cat /proc/sys/kernel/random/uuid | tr -d '-' | cut -c1-16; }
punto() {
  local nombre=$1
  sql sancarlos "INSERT INTO capas.puntos_interes(nombre,tipo,geom)
    VALUES ('$nombre','otro',ST_SetSRID(ST_MakePoint(420000,1150000),5367)) RETURNING id"
}
puntos() { sql "$1" "SELECT count(*) FROM sancarlos.puntos_interes WHERE nombre='$2' AND ST_SRID(geom)=5367"; }
esperar_punto() {
  local nombre=$1 valor=$2 limite=$((SECONDS + 35)) n igual actual
  while (( SECONDS < limite )); do
    igual=1
    for n in "${NODOS[@]}"; do
      actual=$(puntos "$n" "$nombre") || return 1
      if [[ $actual != "$valor" ]]; then igual=0; break; fi
    done
    (( igual == 0 )) || return 0
    sleep 1
  done
  return 1
}
