#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
source "$RAIZ/scripts/respaldos/replicas.sh"
[[ $# == 2 ]] || error 'Invocación interna de sustitución inválida'
n=$1 cont=$2
nodo_valido "$n"
[[ $cont =~ ^sigtec-pitr-[a-f0-9]{16}$ ]] || error 'Copia PITR inválida'
marca="$RAIZ/.sigtec/mantenimiento"
[[ -f $marca && $(cat "$marca") == "$n $cont "* ]] || error 'La sustitución requiere la barrera del coordinador'
paso() { info "$(date -u +%FT%TZ) $*"; }

volumen_datos() {
  docker inspect -f '{{range .Mounts}}{{if and (eq .Destination "/var/lib/postgresql/data") (eq .Type "volume")}}{{.Name}}{{end}}{{end}}' "$1"
}
inactivo() {
  [[ -z $(docker ps --filter "volume=$1" -q) ]] || error "Volumen aún en uso: $1"
}
pg_copia() {
  shift
  consulta_aislada "$cont" "$db" "$usr" "$@"
}
sin_sesiones() {
  local x
  for x in "${NODOS[@]}"; do
    [[ $(sql "$x" "SELECT count(*) FROM pg_stat_activity WHERE pid<>pg_backend_pid()
      AND datname=current_database() AND backend_type='client backend'") == 0 ]] ||
      error "Detenga las sesiones de aplicación en pg-$x"
    [[ $(sql "$x" 'SELECT count(*) FROM pg_prepared_xacts') == 0 ]] || error "Transacciones preparadas en $x"
  done
}
max_ids() {
  local origen=$1 esquema=$2 funcion=pg
  [[ $origen != copia ]] || funcion=pg_copia
  "$funcion" "$origen" <<SQL
SELECT format('SELECT coalesce(max(id),0) FROM %I.%I', '$esquema', capa_codigo)
FROM sig.capa ORDER BY capa_codigo
\gexec
SQL
}

salud
sin_sesiones
img=$(imagen "$n")
usr=$(propietario "$n")
db=$(base "$n")
sis=$(identidad "$n")
activo=$(volumen_datos "pg-$n")
aislado=$(volumen_datos "$cont")
[[ $activo =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]+$ && $aislado == "$cont-datos" && $activo != "$aislado" ]] ||
  error 'Montajes de datos activos o aislados inválidos'
[[ $(docker inspect -f '{{.Image}}' "$cont") == "$img" ]] || error 'La imagen activa cambió'
[[ $(pg_copia copia -c 'SELECT system_identifier FROM pg_control_system()') == "$sis" ]] || error 'Clúster de la copia distinto'
nueva_tli=$(pg_copia copia -c 'SELECT timeline_id FROM pg_control_checkpoint()')
anterior_tli=$(sql "$n" "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint")
[[ $nueva_tli =~ ^[0-9]+$ && $anterior_tli =~ ^[0-9]+$ ]] && (( nueva_tli > anterior_tli )) ||
  error "Timeline promovida $nueva_tli debe superar la timeline activa $anterior_tli"
[[ $(pg_copia copia -c 'SELECT count(*) FROM pg_tablespace WHERE spcname NOT IN ($$pg_default$$,$$pg_global$$)') == 0 ]] ||
  error 'La copia tiene tablespaces externos'
[[ $(sql "$n" 'SELECT count(*) FROM pg_tablespace WHERE spcname NOT IN ($$pg_default$$,$$pg_global$$)') == 0 ]] ||
  error 'El nodo activo tiene tablespaces externos'
filtro=$(filtro_sub "$n")
for origen in "$n" copia; do
  funcion=pg
  [[ $origen != copia ]] || funcion=pg_copia
  [[ $("$funcion" "$origen" -c "SELECT count(*) FROM pg_subscription
     WHERE subdbid<>(SELECT oid FROM pg_database WHERE datname=current_database()) OR subname NOT IN ($filtro)") == 0 ]] ||
    error "Hay suscripciones ajenas a los contratos de recuperación en $origen"
done
[[ $(sql "$n" 'SELECT count(*) FROM pg_replication_slots WHERE slot_type <> $$logical$$ OR
   database IS DISTINCT FROM current_database() OR plugin IS DISTINCT FROM $$pgoutput$$') == 0 ]] ||
  error 'El nodo tiene slots no gestionados por SIG-TEC'
[[ $(sql "$n" "SELECT count(*) FROM pg_replication_slots WHERE slot_name NOT IN ($(filtro_sub central))
  AND slot_name !~ '^pg_[0-9]+_sync_[0-9]+_[0-9]+$'") == 0 ]] || error 'El nodo tiene slots ajenos a SIG-TEC'

# Medimos los datos propietarios antes de desmontar la topología.
referencias=()
for c in "${CAMPUS[@]}"; do
  origen=$c; [[ $c != "$n" ]] || origen=copia
  huella=$(huella_geo "$origen" "$c")
  [[ $(wc -l <<<"$huella") == 8 ]] || error "Faltan capas propietarias: $c"
  referencias+=("$huella")
done
piso=0
if [[ $n != central ]]; then
  for x in "${NODOS[@]}" copia; do
    alto=$(max_ids "$x" "$n")
    while read -r id; do
      [[ $id =~ ^[0-9]+$ ]] || error 'ID geográfico inesperado'
      if (( id > piso )); then piso=$id; fi
    done <<<"$alto"
  done
  for x in "$n" copia; do
    funcion=pg
    [[ $x != copia ]] || funcion=pg_copia
    sec=$("$funcion" "$x" -c "SELECT last_value FROM $n.seq_id_global")
    [[ $sec =~ ^[0-9]+$ ]] || error 'Secuencia geográfica inesperada'
    if (( sec > piso )); then piso=$sec; fi
  done
  paso "Máximo histórico conservador en $n: $piso"
else
  sec_usuarios=$(sql central "SELECT greatest((SELECT last_value FROM auth.usuario_usuario_id_seq),
                                               (SELECT coalesce(max(usuario_id),0) FROM auth.usuario))")
  sec_estilos=$(sql central "SELECT greatest((SELECT last_value FROM public.layer_styles_id_seq),
                                               (SELECT coalesce(max(id),0) FROM public.layer_styles))")
  for c in "${CAMPUS[@]}"; do
    id=$(sql "$c" 'SELECT coalesce(max(id),0) FROM public.layer_styles')
    if (( id > sec_estilos )); then sec_estilos=$id; fi
  done
fi

paso 'Pausando suscripciones y verificando el fin de sus workers'
pausar_replicas "$n"
limpiar_copias_pendientes "$n"
pg_copia copia <<SQL
SELECT format('ALTER SUBSCRIPTION %I DISABLE',subname)
FROM pg_subscription WHERE subenabled AND subname IN ($filtro)
\gexec
SQL
[[ $(pg_copia copia -c 'SELECT count(*) FROM pg_subscription WHERE subenabled') == 0 ]] ||
  error 'La copia conserva suscripciones habilitadas'
[[ $(pg_copia copia -c 'SELECT count(*) FROM pg_prepared_xacts') == 0 ]] ||
  error 'La copia contiene transacciones preparadas'
sin_sesiones
# Archivar lo que quede en la timeline anterior antes de parar el servidor.
bash "$RAIZ/scripts/respaldos/verificar_wal.sh" "$n" --rotar

paso "Deteniendo solo el nodo operativo pg-$n y la copia aislada"
docker stop -t 60 "$cont" "pg-$n" >/dev/null
inactivo "$activo"; inactivo "$aislado"
original="sigtec-original-${cont#sigtec-pitr-}-datos"
docker volume create --label sigtec.operacion=original --label "sigtec.nodo=$n" "$original" >/dev/null
paso "Preservando el volumen original en $original"
docker run --rm --network none --entrypoint bash \
  --mount "type=volume,source=$activo,target=/origen,readonly" \
  --mount "type=volume,source=$original,target=/original" "$img" -ceu '
    export LC_ALL=C
    test -z "$(ls -A /original)"
    test ! -e /origen/postmaster.pid
    pg_controldata /origen | grep -E "^Database cluster state: +shut down$"
    cp -a /origen/. /original/
    diff -qr /origen /original
    test "$(stat -c "%u:%g:%a" /origen)" = "$(stat -c "%u:%g:%a" /original)"
    sync -f /original
  '
paso "Copia original verificada. Transfiriendo la copia PITR a $activo"
inactivo "$activo"; inactivo "$aislado"; inactivo "$original"
docker run --rm --network none --entrypoint bash \
  --mount "type=volume,source=$activo,target=/destino" \
  --mount "type=volume,source=$aislado,target=/origen,readonly" \
  --mount "type=volume,source=$original,target=/original,readonly" "$img" -ceu '
    export LC_ALL=C
    test ! -e /origen/postmaster.pid
    test ! -e /origen/recovery.signal
    test ! -e /origen/standby.signal
    test -f /origen/sigtec_init_ok
    test -f /original/PG_VERSION
    test -f /destino/PG_VERSION
    for dir in /origen /destino /original; do
      pg_controldata "$dir" | grep -E "^Database system identifier: +$1$"
      pg_controldata "$dir" | grep -E "^Database cluster state: +shut down$"
    done
    diff -qr /original /destino
    find /destino -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    cp -a /origen/. /destino/
    diff -qr /origen /destino
    test "$(stat -c "%u:%g:%a" /destino)" = "$(id -u postgres):$(id -g postgres):700"
    sync -f /destino
  ' -- "$sis"

paso "Arrancando pg-$n con sus suscripciones antiguas deshabilitadas"
docker start "pg-$n" >/dev/null
limite=$((SECONDS + 120))
until [[ $(docker inspect -f '{{.State.Health.Status}}' "pg-$n") == healthy ]]; do
  (( SECONDS < limite )) || error "pg-$n no alcanzó estado healthy. Original conservado en $original"
  sleep 2
done
[[ $(identidad "$n") == "$sis" && $(sql "$n" "SELECT coalesce(sig.fn_esquema_local(),'central')") == "$n" &&
   $(sql "$n" 'SELECT count(*) FROM pg_subscription WHERE subenabled') == 0 ]] ||
  error 'Falló la verificación de identidad o de suscripciones del nodo reemplazado'
historia=$(printf '%08X.history' "$nueva_tli")
# La copia se promovió con archive_mode=off. Publicar su historial con el
# mismo archivador antes de validar el primer segmento de la nueva timeline.
docker exec -u postgres "pg-$n" bash -ceu '
  f="$PGDATA/pg_wal/$1"
  test -s "$f"
  bash /etc/postgresql/archivar_wal.sh "$f" "$1"
  cmp "$f" "/wal_archive/$2/$1"
' -- "$historia" "$sis"
paso "Historial archivado y verificado: $historia"
if [[ $n != central ]]; then
  sql "$n" "SELECT setval('$n.seq_id_global', greatest($piso, (SELECT last_value FROM $n.seq_id_global)), true)"
else
  sql central "SELECT setval('auth.usuario_usuario_id_seq',
    greatest($sec_usuarios,(SELECT last_value FROM auth.usuario_usuario_id_seq)), true);
    SELECT setval('public.layer_styles_id_seq',
    greatest($sec_estilos,(SELECT last_value FROM public.layer_styles_id_seq)), true);"
fi
paso 'Reconstruyendo réplicas geográficas y de estilos desde sus propietarios'
resincronizar "$n"
i=0
for c in "${CAMPUS[@]}"; do
  [[ $(huella_geo "$c" "$c") == "${referencias[i]}" ]] || error "Cambió la huella propietaria de $c"
  i=$((i + 1))
done
bash "$RAIZ/scripts/respaldos/verificar_wal.sh" "$n" --rotar
[[ $(sql "$n" "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint") == "$nueva_tli" ]] ||
  error 'El nodo arrancó en una timeline distinta'
paso "Sustitución validada. Nodo=$n timeline=$nueva_tli volumen_original=$original"
