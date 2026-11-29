#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
case ${1:-} in
  --fuera-de-linea|--incompatible) [[ $# == 1 ]] || error 'Argumentos inesperados'; laboratorio;;
  --continuar-interrupciones)
    [[ $# == 3 && $2 =~ ^[0-9]+$ && $3 =~ ^[0-9]+$ ]] || error 'Indique los IDs A y B'
    laboratorio sancarlos;;
  *) error 'Uso: probar_auditoria_pitr.sh --fuera-de-linea | --incompatible | --continuar-interrupciones A B';;
esac
export SIGTEC_EVIDENCIA="$RAIZ/.sigtec/evidencia/auditoria-2"
mkdir -p "$SIGTEC_EVIDENCIA"
rec="$RAIZ/scripts/recuperar_2pc.sh"
crear="$RAIZ/scripts/crear_usuario.sh"
pitr="$RESP/recuperar_pitr.sh"
marca=$(ident_prueba)
fecha() { sql "$1" "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')"; }
timeline() { sql "$1" "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint"; }
estado() { docker inspect -f '{{.State.Running}}' pg-sancarlos; }
montura=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' pg-sancarlos)
img=$(imagen sancarlos)
resumen_volumen() {
  docker volume inspect "$1" >/dev/null || return 1
  docker run --rm --network none --mount "type=volume,source=$1,target=/datos,readonly" \
    --entrypoint bash "$img" -euo pipefail -c 'tar --sort=name -cf - -C /datos . | sha256sum'
}
parar_si_falla() {
  # Si no comenzó el cutover, devolver el nodo detenido por la prueba.
  if [[ $(estado) == false ]] && [[ ! -e "$RAIZ/.sigtec/mantenimiento" ]]; then
    docker start pg-sancarlos >/dev/null
  fi
}
cliente_editor() {
  docker exec pg-sancarlos bash -ceu '
     export PGPASSWORD="$SIGTEC_DEMO_PASSWORD" LC_ALL=C
     exec psql -h 127.0.0.1 -XwAt -U editor_sancarlos -d "$POSTGRES_DB" -c "SELECT 1"
  '
}
fase() { bash "$rec" recuperacion estado; }


esperar_id() {
  local id=$1 esperado=$2 limite=$((SECONDS+35)) x actual iguales
  while (( SECONDS < limite )); do
    iguales=1
    for x in "${NODOS[@]}"; do
      actual=$(sql "$x" "SELECT count(*) FROM sancarlos.puntos_interes WHERE id=$id") || return 1
      if [[ $actual != "$esperado" ]]; then iguales=0; break; fi
    done
    (( iguales == 0 )) || return 0
    sleep 1
  done
  return 1
}

comprobar_interrupciones() {
  salida=$(fase); printf '%s\n' "$salida"
  prueba 'El diario conserva la etapa ORIGINAL_PRESERVED' grep -Fq '"etapa": "ORIGINAL_PRESERVED"' <<<"$salida"
  (( FAIL == 0 )) || resultado
  original=$(sed -n 's/^  "original": "\(.*\)",$/\1/p' <<<"$salida")
  [[ $original =~ ^sigtec-original-[a-f0-9]{16}-datos$ ]] || error 'Volumen original inesperado'
  resumen_volumen "$original"
  prueba 'La transferencia se interrumpió tras una copia parcial real' rechaza_con \
  'destino incompleto' env SIGTEC_ADMIN_FALLO=transferencia bash "$rec" recuperacion reanudar --confirmar sancarlos
  salida=$(fase); printf '%s\n' "$salida"
  prueba 'El diario conserva la etapa TRANSFER_IN_PROGRESS' grep -Fq '"etapa": "TRANSFER_IN_PROGRESS"' <<<"$salida"
  prueba 'Nodo operativo detenido e incompleto durante el incidente' iguales "$(estado)" false
  prueba 'PGDATA parcial sin pg_control comprobado por Docker con montaje de solo lectura' docker run --rm --network none \
  --mount "type=volume,source=$montura,target=/datos,readonly" --entrypoint bash "$img" -ceu \
  'test -f /datos/PG_VERSION && test ! -f /datos/global/pg_control'
  (( FAIL == 0 )) || resultado
  prueba 'Resincronización incompatible bloqueada durante incidente' rechaza_con 'Mantenimiento interrumpido' \
  bash "$RESP/resincronizar_nodo.sh" limon --confirmar limon --escrituras-detenidas
  prueba 'Creación 2PC bloqueada durante la sustitución interrumpida' rechaza_con 'Mantenimiento interrumpido' \
  bash "$crear" "aud_en_corte_$marca" --stdin sancarlos consulta 'Prueba administrativa'
  prueba 'El reinicio del restaurado conservó la barrera' rechaza_con \
  'interrupción en arranque' env SIGTEC_ADMIN_FALLO=arranque bash "$rec" recuperacion reanudar --confirmar sancarlos
  salida=$(fase); printf '%s\n' "$salida"
  prueba 'El diario registra NODE_STARTED antes de reconstruir replicación' grep -Fq '"etapa": "NODE_STARTED"' <<<"$salida"
  prueba 'Conexión real del editor rechazada tras arrancar el restaurado' rechaza_con \
  'pg_hba.conf rejects connection' cliente_editor
  (( FAIL == 0 )) || resultado
  prueba 'Rollback físico tardío rechazado' rechaza_con 'cerrada desde el intento de arranque' \
  bash "$rec" recuperacion original --confirmar sancarlos
  prueba 'Reanudación sin relanzar la copia concluyó mantenimiento' bash "$rec" recuperacion reanudar --confirmar sancarlos
  prueba 'A volvió a los seis nodos' esperar_id "$ida" 1
  prueba 'B quedó ausente en los seis nodos' esperar_id "$idb" 0
  prueba 'Editor vuelve a conectarse tras completar la reanudación' cliente_editor
  prueba 'Volumen original preservado tras la reanudación' docker volume inspect -f '{{.Name}}' "$original"
  resultado
}

if [[ $1 == --continuar-interrupciones ]]; then
  ida=$2 idb=$3
  prueba 'El diario permitió terminar de preservar el original' rechaza_con \
    'interrupción en original' env SIGTEC_ADMIN_FALLO=original bash "$rec" recuperacion reanudar --confirmar sancarlos
  comprobar_interrupciones
  exit
fi

if [[ $1 == --incompatible ]]; then
  nodos=(sancarlos central)
  declare -A bases horas timelines ident copias
  for n in "${nodos[@]}"; do
    salida=$(bash "$RESP/respaldo_fisico.sh" "$n")
    read -r _ id <<<"$salida"
    bases[$n]=$id; timelines[$n]=$(timeline "$n"); ident[$n]=$(docker inspect -f '{{.State.StartedAt}}' "pg-$n")
  done
  for n in "${nodos[@]}"; do
    horas[$n]=$(fecha "$n")
    sleep 1
    # Fuerza un commit normal anterior a cualquier PREPARE del usuario.
    sql "$n" 'UPDATE transacciones.instalacion SET unica=unica'
  done
  usuario="aud_pitr_$marca"
  salida=$(printf '%s' 'Clave de laboratorio' | bash "$crear" "$usuario" --stdin sancarlos editor 'Prueba PITR incompatible')
  tx=$(awk '/^Transacci/ {print $2; exit}' <<<"$salida")
  [[ $tx =~ ^[a-f0-9]{32}$ ]] || error 'Falta ID de transacción'
  printf 'COMMIT %s usuario=%s\n' "$tx" "$usuario"
  for n in "${nodos[@]}"; do
    bash "$RESP/verificar_wal.sh" "$n" --rotar
    copias[$n]=$(bash "$pitr" aislar "$n" "${bases[$n]}" "${horas[$n]}" "${timelines[$n]}")
    copia=${copias[$n]}
    printf '%s respaldo=%s objetivo=%s copia=%s\n' "$n" "${bases[$n]}" "${horas[$n]}" "$copia"
    bash "$pitr" promover "$copia"
    prueba "$n: se bloqueó PITR incompatible con COMMIT previo" rechaza_con "contradice COMMIT" \
      bash "$pitr" sustituir "$n" "$copia" --confirmar "$n" --escrituras-detenidas
    prueba "$n: se conservó activo original y copia aislada" iguales \
      "$(docker inspect -f '{{.State.StartedAt}}' "pg-$n")|$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$copia")" "${ident[$n]}|none"
  done
  prueba 'La decisión sigue siendo COMMIT' grep -Fq '"decision": "COMMIT"' < <(bash "$rec" estado "$tx")
  resultado
  exit
fi

trap parar_si_falla EXIT
a="aud_off_a_$marca"; b="aud_off_b_$marca"
salida=$(bash "$RESP/respaldo_fisico.sh" sancarlos)
read -r _ id <<<"$salida"
tli=$(timeline sancarlos)
ida=$(punto "$a")
objetivo=$(fecha sancarlos)
sleep 1
idb=$(punto "$b")
printf 'respaldo=%s timeline=%s objetivo=%s A=%s B=%s\n' "$id" "$tli" "$objetivo" "$ida" "$idb"
esperar_punto "$a" 1 || error 'A no converge'
esperar_punto "$b" 1 || error 'B no converge'
bash "$RESP/verificar_wal.sh" sancarlos --rotar
docker stop -t 60 pg-sancarlos >/dev/null
prueba 'Original detenido antes de PITR' iguales "$(estado)" false
antes=$(resumen_volumen "$montura"); printf 'SHA volumen original detenido=%s\n' "$antes"
copia=$(bash "$pitr" aislar sancarlos "$id" "$objetivo" "$tli")
prueba 'Original seguía detenido al alcanzar el objetivo' iguales "$(estado)" false
despues=$(resumen_volumen "$montura"); printf 'SHA volumen original tras aislamiento=%s\n' "$despues"
prueba 'Volumen original inalterado durante PITR' iguales "$antes" "$despues"
base_aislada=$(docker inspect -f '{{index .Config.Labels "sigtec.base"}}' "$copia")
usr_aislado=$(docker inspect -f '{{index .Config.Labels "sigtec.usuario"}}' "$copia")
prueba 'PITR offline recuperó A, excluyó B y quedó pausado' iguales \
  "$(consulta_aislada "$copia" "$base_aislada" "$usr_aislado" -c "
    SELECT count(*) FILTER (WHERE id=$ida) || '|' || count(*) FILTER (WHERE id=$idb) || '|' ||
           pg_get_wal_replay_pause_state() FROM sancarlos.puntos_interes")" '1|0|paused'
negativo=19001001T000000Z-${marca:0:8}
origen=$(montaje limon /backups)
destino=$(montaje sancarlos /backups)
otro=$(docker run --rm --network none --mount "type=bind,source=$origen,target=/origen,readonly" \
  --entrypoint bash "$img" -euo pipefail -c 'find /origen/fisicos -mindepth 2 -maxdepth 2 -name manifiesto |
    sort | tail -n 1 | xargs -r dirname | xargs -r basename')
id_valido "$otro"
sistema=$(docker inspect -f '{{index .Config.Labels "sigtec.sistema"}}' "$copia")
docker run --rm --network none --entrypoint bash \
  --mount "type=bind,source=$origen,target=/origen,readonly" --mount "type=bind,source=$destino,target=/destino" \
  "$img" -ceu 'test ! -e "/destino/fisicos/$2"; cp -a "/origen/fisicos/$1" "/destino/fisicos/$2"' -- "$otro" "$negativo"
prueba 'PITR offline rechazó un respaldo de otro nodo' rechaza_con 'incompatible con el nodo' \
  bash "$pitr" aislar sancarlos "$negativo" "$objetivo" "$tli"
docker run --rm --network none --entrypoint bash --mount "type=bind,source=$destino,target=/destino" \
  "$img" -ceu 'sed -i -e "s/^nodo=.*/nodo=sancarlos/" -e "s/^sistema=.*/sistema=$2/" "/destino/fisicos/$1/manifiesto"' -- "$negativo" "$sistema"
prueba 'PITR offline rechazó control nativo incompatible aunque el manifiesto coincidía' \
  rechaza_con 'incompatible con el nodo' bash "$pitr" aislar sancarlos "$negativo" "$objetivo" "$tli"
docker run --rm --network none --entrypoint bash --mount "type=bind,source=$destino,target=/destino" "$img" -ceu '
  [[ $1 =~ ^19001001T000000Z-[a-f0-9]{8}$ ]]; rm -rf -- "/destino/fisicos/$1"
' -- "$negativo"
(( FAIL == 0 )) || resultado
bash "$pitr" promover "$copia"
prueba 'El reemplazo del original detenido llegó a preservar el volumen' rechaza_con \
  'interrupción en original' env SIGTEC_ADMIN_FALLO=original bash "$pitr" sustituir sancarlos "$copia" \
  --confirmar sancarlos --escrituras-detenidas
comprobar_interrupciones
