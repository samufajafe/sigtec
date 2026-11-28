#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
source "$RAIZ/scripts/transacciones/python.sh"
uso='Uso: recuperar_pitr.sh aislar <nodo> <id> <fecha ISO con zona> <timeline> [--timeout s]
     recuperar_pitr.sh promover <contenedor>
     recuperar_pitr.sh sustituir <nodo> <contenedor> --confirmar <nodo> --escrituras-detenidas'

etiqueta() { docker inspect -f "{{index .Config.Labels \"sigtec.$2\"}}" "$1"; }

leer_copia() {
  cont=$1
  [[ $cont =~ ^sigtec-pitr-[a-f0-9]{16}$ ]] || error 'Nombre de recuperación inválido'
  [[ $(etiqueta "$cont" operacion) == pitr ]] || error 'El contenedor no es una copia PITR'
  [[ $(docker inspect -f '{{.HostConfig.NetworkMode}}' "$cont") == none ]] || error 'La copia PITR perdió su aislamiento'
  n=$(etiqueta "$cont" nodo); nodo_valido "$n"
  db=$(etiqueta "$cont" base)
  usr=$(etiqueta "$cont" usuario)
  sistema=$(etiqueta "$cont" sistema)
  [[ $sistema =~ ^[0-9]+$ ]] || error 'Identidad de clúster inválida'
}

consulta_pitr() { consulta_aislada "$cont" "$db" "$usr" -c "$1"; }
objetivo_confirmado() {
  local salida
  salida=$(docker logs --tail 80 "$cont" 2>&1)
  grep -Fq 'pausing at the end of recovery' <<<"$salida"
}
fallo_copia() {
  docker logs --tail 40 "$cont" >&2
  error "$1. Copia conservada: $cont"
}

aislar() {
  (( $# == 4 || $# == 6 )) || error "$uso"
  local id=$2 objetivo=$3 timeline=$4 espera=120 archivo img ruta ts estado
  n=$1
  if (( $# == 6 )); then
    [[ $5 == --timeout ]] || error "$uso"
    segundos "$6"; espera=$6
  fi
  [[ $objetivo =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$ ]] ||
    error 'Indique fecha ISO 8601 con zona explícita'
  [[ $timeline =~ ^[1-9][0-9]{0,9}$ ]] && (( timeline <= 4294967295 )) || error 'Timeline inválida'
  ruta=$(ruta_respaldo "$n" fisicos "$id")
  archivo=$(montaje "$n" /wal_archive)
  img=$(imagen "$n")
  usr=$(propietario "$n")
  db=$(base "$n")
  sistema=$(identidad "$n")
  [[ $sistema =~ ^[0-9]+$ ]] || error 'Identidad de clúster inválida'
  ts=$(pg "$n" -v objetivo="$objetivo" <<'SQL'
SELECT to_char(:'objetivo'::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US"+00"');
SQL
)
  [[ -n $ts ]] || error 'Fecha objetivo inválida'
  local datos=(--mount "type=bind,source=$ruta,target=/base,readonly"
               --mount "type=bind,source=$archivo,target=/archivo,readonly")
  local meta
  meta=$(docker run --rm --network none "${datos[@]}" --entrypoint bash "$img" -ceu '
    export LC_ALL=C
    cd /base
    grep -Fxq "nodo=$1" manifiesto
    grep -Fxq "sistema=$2" manifiesto
    grep -Fxq "base=$4" manifiesto
    grep -Fxq "usuario=$5" manifiesto
    grep -Fxq tipo=fisico manifiesto
    grep -Fxq estado=verificado manifiesto
    [[ $(cat datos/PG_VERSION) == 16 ]]
    [[ -d datos/pg_tblspc && -z $(ls -A datos/pg_tblspc) ]]
    [[ $(pg_controldata datos | awk -F ": *" "/^Database system identifier:/ {print \$2}") == "$2" ]]
    tli=$(awk "/^START TIMELINE:/ {print \$3}" datos/backup_label)
    grep -Fxq "timeline=$tli" manifiesto
    (( tli <= $3 ))
    if (( tli < $3 )); then test -s "/archivo/$2/$(printf "%08X" "$3").history"; fi
    test -d "/archivo/$2"
    diff -u SHA256SUMS <(sha256sum datos/backup_manifest)
    pg_verifybackup datos >&2
    sed -n "s/^fin=//p" manifiesto
  ' -- "$n" "$sistema" "$timeline" "$db" "$usr") || error 'Respaldo o archivo WAL incompatible con el nodo, el clúster o la timeline'
  [[ -n $meta ]] || error 'Falta la hora de finalización del respaldo'
  [[ $(pg "$n" -v objetivo="$ts" -v fin="$meta" <<'SQL'
SELECT :'objetivo'::timestamptz > :'fin'::timestamptz;
SQL
) == t ]] || error 'El objetivo debe ser posterior al fin del respaldo físico'

  cont="sigtec-pitr-$(docker exec "pg-$n" cat /proc/sys/kernel/random/uuid | tr -d '-' | cut -c1-16)"
  [[ $cont =~ ^sigtec-pitr-[a-f0-9]{16}$ ]] || error 'Identificador de copia inválido'
  local vol="$cont-datos" montado
  montado="type=volume,source=$vol,target=/var/lib/postgresql/data"
  docker volume create --label sigtec.operacion=pitr --label "sigtec.nodo=$n" "$vol" >/dev/null
  info "Copia $cont, volumen $vol, objetivo $ts, timeline $timeline"
  docker run --rm --network none "${datos[@]:0:2}" --mount "$montado" --entrypoint bash "$img" -ceu '
    [[ -z $(ls -A "$PGDATA") ]]
    cp -a /base/datos/. "$PGDATA/"
    chown -R postgres:postgres "$PGDATA"
    chmod 0700 "$PGDATA"
    touch "$PGDATA/recovery.signal"
    chown postgres:postgres "$PGDATA/recovery.signal"
  '
  docker run -d --name "$cont" --network none --user postgres \
    --label sigtec.operacion=pitr --label "sigtec.nodo=$n" --label "sigtec.sistema=$sistema" \
    --label "sigtec.base=$db" --label "sigtec.usuario=$usr" --label "sigtec.objetivo=$ts" \
    --mount "$montado" "${datos[@]:2:2}" --entrypoint postgres "$img" \
    -c port=55432 -c listen_addresses= -c hot_standby=on -c archive_mode=off -c lc_messages=C \
    -c max_logical_replication_workers=0 -c max_prepared_transactions=20 \
    -c max_wal_senders=40 -c max_replication_slots=40 -c max_worker_processes=40 \
    -c "restore_command=cp /archivo/$sistema/%f %p" -c "recovery_target_time=$ts" \
    -c "recovery_target_timeline=$timeline" -c recovery_target_action=pause >/dev/null

  local limite=$((SECONDS + espera))
  while (( SECONDS < limite )); do
    [[ $(docker inspect -f '{{.State.Running}}' "$cont") == true ]] || fallo_copia 'PostgreSQL se detuvo durante PITR'
    estado=$(consulta_pitr "SELECT pg_is_in_recovery() AND pg_get_wal_replay_pause_state()='paused'" 2>/dev/null) || estado=
    if [[ $estado == t ]]; then
      objetivo_confirmado || fallo_copia 'La pausa no corresponde al fin de la recuperación'
      [[ $(consulta_pitr 'SELECT system_identifier FROM pg_control_system()') == "$sistema" ]] || fallo_copia 'Clúster recuperado inesperado'
      [[ $(consulta_pitr "SELECT coalesce(sig.fn_esquema_local(),'central')") == "$n" ]] || fallo_copia 'Identidad SIG-TEC inesperada'
      consulta_pitr "SELECT 'PITR pausado: LSN=' || pg_last_wal_replay_lsn() || ', último commit=' || pg_last_xact_replay_timestamp()" >&2
      printf '%s\n' "$cont"
      return
    fi
    sleep 1
  done
  fallo_copia 'Timeout: PostgreSQL no confirmó la llegada al objetivo'
}

promover() {
  (( $# == 1 )) || error "$uso"
  leer_copia "$1"
  [[ $(consulta_pitr "SELECT pg_is_in_recovery() AND pg_get_wal_replay_pause_state()='paused'") == t ]] &&
    objetivo_confirmado ||
    error 'La copia no está pausada en el objetivo'
  [[ $(consulta_pitr 'SELECT count(*) FROM pg_prepared_xacts') == 0 ]] || error 'La copia tiene transacciones preparadas'
  # Termina la recuperación pausada en el target; mantiene red y workers aislados.
  consulta_pitr 'SELECT pg_wal_replay_resume()' >/dev/null
  local limite=$((SECONDS + 45))
  until [[ $(consulta_pitr 'SELECT pg_is_in_recovery()') == f ]]; do
    (( SECONDS < limite )) || fallo_copia 'La promoción no finalizó'
    sleep 1
  done
  consulta_pitr "CHECKPOINT;" >/dev/null
  consulta_pitr "SELECT 'Promovido a timeline ' || timeline_id FROM pg_control_checkpoint()"
}

sustituir() {
  [[ $# == 5 && $3 == --confirmar && $1 == "$4" && $5 == --escrituras-detenidas ]] || error "$uso"
  leer_copia "$2"
  [[ $1 == "$n" ]] || error 'Nodo distinto al de la copia PITR'
  salud
  [[ $(identidad "$n") == "$sistema" ]] || error 'La identidad activa cambió desde la recuperación'
  [[ $(consulta_pitr 'SELECT pg_is_in_recovery()') == f ]] || error 'Promueva la copia antes de continuar'
  mkdir -p "$RAIZ/.sigtec/evidencia"
  diario=$(mktemp "$RAIZ/.sigtec/evidencia/sustituir-$n-XXXXXXXX.log")
  info "Diario: $diario"
  local ruta_diario=$diario
  if [[ ${OSTYPE:-} == msys* ]]; then ruta_diario=$(cygpath -w "$diario"); fi
  "${PYTHON[@]}" "$COORDINADOR" mantenimiento "$n" "$cont" "$usr" "$db" "$ruta_diario" \
    --confirmar "$n" --escrituras-detenidas 2>&1 | tee -a "$diario"
}

accion=${1:-}
[[ -n $accion ]] || error "$uso"
shift
case $accion in
  aislar) aislar "$@";;
  promover) promover "$@";;
  sustituir) sustituir "$@";;
  *) error "$uso";;
esac
