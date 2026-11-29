#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
source "$RAIZ/scripts/respaldos/replicas.sh"
[[ ${SIGTEC_ADMIN_ID:-} =~ ^[a-f0-9]{16}$ && $# -ge 2 ]] || error 'Invocación interna: use el coordinador'
fase=$1 n=$2
nodo_valido "$n"
if [[ $fase == replicas ]]; then resincronizar "$n"; exit; fi
[[ $# -ge 7 ]] || error 'Metadatos de sustitución incompletos'
cont=$3 activo=$4 aislado=$5 original=$6 sis=$7
[[ $cont =~ ^sigtec-pitr-[a-f0-9]{16}$ && $aislado == "$cont-datos" &&
   $original == "sigtec-original-$SIGTEC_ADMIN_ID-datos" && $sis =~ ^[0-9]+$ &&
   $activo =~ ^[A-Za-z0-9][A-Za-z0-9_.-]+$ && $activo != "$aislado" && $activo != "$original" ]] ||
  error 'Metadatos de sustitución inválidos'
img=$(imagen "$n")
label="sigtec.mantenimiento=$SIGTEC_ADMIN_ID"
paso() { info "$(date -u +%FT%TZ) $*"; }
volumen_datos() {
  docker inspect -f '{{range .Mounts}}{{if and (eq .Destination "/var/lib/postgresql/data") (eq .Type "volume")}}{{.Name}}{{end}}{{end}}' "$1"
}
inactivo() {
  local uso
  uso=$(docker ps --filter "volume=$1" -q)
  [[ -z $uso ]] || error "Volumen aún en uso: $1"
}
pg_copia() {
  shift
  consulta_aislada "$cont" "$db" "$usr" "$@"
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


preparar() {
salud
usr=$(propietario "$n")
db=$(base "$n")
[[ $(identidad "$n") == "$sis" ]] || error "Clúster activo inesperado"
[[ $(volumen_datos "pg-$n") == "$activo" && $(volumen_datos "$cont") == "$aislado" ]] ||
  error 'Los volúmenes ya no coinciden con el diario'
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
piso=0 sec_usuarios=0 sec_estilos=0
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
# Archivar lo que quede en la timeline anterior antes de parar el servidor.
bash "$RAIZ/scripts/respaldos/verificar_wal.sh" "$n" --rotar


printf 'SIGTEC_PLAN %s %s %s %s %s\n' "$piso" "$sec_usuarios" "$sec_estilos" "$anterior_tli" "$nueva_tli"
for huella in "${referencias[@]}"; do
  sed 's/^/SIGTEC_REF /' <<<"$huella"
done
if [[ $n != central ]]; then
  huella_geo "$n" "$n" | sed 's/^/SIGTEC_ORIG /'
fi

}

parar() {
  local equipo
  for equipo in "$cont" "pg-$n"; do
    if [[ $(docker inspect -f '{{.State.Running}}' "$equipo") == true ]]; then
      docker stop -t 60 "$equipo" >/dev/null
    fi
  done
  inactivo "$activo"; inactivo "$aislado"
}

preservar() {
  inactivo "$activo"; inactivo "$aislado"; inactivo "$original"
  docker volume create --label sigtec.operacion=original --label "$label" --label "sigtec.nodo=$n" "$original" >/dev/null
  [[ $(docker volume inspect -f '{{index .Labels "sigtec.mantenimiento"}}' "$original") == "$SIGTEC_ADMIN_ID" ]] ||
    error 'Volumen original de otra operación'
  docker run --rm --network none --label "$label" --entrypoint bash \
    --mount "type=volume,source=$activo,target=/origen,readonly" \
    --mount "type=volume,source=$aislado,target=/aislado,readonly" \
    --mount "type=volume,source=$original,target=/original" "$img" -euo pipefail -c '
      export LC_ALL=C
      for d in /origen /aislado; do
        test ! -e "$d/postmaster.pid"
        pg_controldata "$d" | grep -Eq "^Database system identifier: +$1$"
        pg_controldata "$d" | grep -Eq "^Database cluster state: +shut down$"
      done
      cp -a /origen/. /original/
      diff -qr /origen /original
      sync -f /original
      for d in original aislado; do
        hash=$(tar --sort=name -cf - -C "/$d" . | sha256sum | cut -d " " -f1)
        printf "SIGTEC_SHA %s %s\n" "$d" "$hash"
      done
    ' -- "$sis"
}

transferir() {
  local destino=$1
  [[ $destino == pitr || $destino == original ]] || error 'Origen de transferencia inválido'
  inactivo "$activo"; inactivo "$aislado"; inactivo "$original"
  [[ $(docker volume inspect -f '{{index .Labels "sigtec.mantenimiento"}}' "$original") == "$SIGTEC_ADMIN_ID" ]] ||
    error 'Volumen original de otra operación'
  docker run --rm --network none --label "$label" --entrypoint bash \
    --mount "type=volume,source=$activo,target=/destino" \
    --mount "type=volume,source=$aislado,target=/aislado,readonly" \
    --mount "type=volume,source=$original,target=/original,readonly" "$img" -euo pipefail -c '
      export LC_ALL=C
      for d in /original /aislado; do
        test ! -e "$d/postmaster.pid"
        test -f "$d/sigtec_init_ok"
        pg_controldata "$d" | grep -Eq "^Database system identifier: +$1$"
        pg_controldata "$d" | grep -Eq "^Database cluster state: +shut down$"
      done
      test "$(tar --sort=name -cf - -C /original . | sha256sum | cut -d " " -f1)" = "$2"
      test "$(tar --sort=name -cf - -C /aislado . | sha256sum | cut -d " " -f1)" = "$3"
      fuente=/aislado
      if [[ $4 == original ]]; then fuente=/original; fi
      test ! -e /destino/postmaster.pid
      test ! -e "$fuente/recovery.signal"
      test ! -e "$fuente/standby.signal"
      find /destino -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
      if [[ $5 == transferencia ]]; then
        cp -a "$fuente/PG_VERSION" /destino/
        sync -f /destino
        echo "Inyección: destino incompleto, solo contiene PG_VERSION"
        exit 75
      fi
      cp -a "$fuente/." /destino/
      diff -qr "$fuente" /destino
      test "$(stat -c "%u:%g:%a" /destino)" = "$(id -u postgres):$(id -g postgres):700"
      sync -f /destino
    ' -- "$sis" "$SIGTEC_PLAN_SHA_ORIGINAL" "$SIGTEC_PLAN_SHA_AISLADO" "$destino" "${SIGTEC_FALLO_ACTIVO:-}"
}

arrancar() {
paso "Arrancando pg-$n con sus suscripciones antiguas deshabilitadas"
if [[ $(docker inspect -f '{{.State.Running}}' "pg-$n") != true ]]; then docker start "pg-$n" >/dev/null; fi
limite=$((SECONDS + 120))
until [[ $(docker inspect -f '{{.State.Health.Status}}' "pg-$n") == healthy ]]; do
  (( SECONDS < limite )) || error "pg-$n no alcanzó estado healthy. Original conservado en $original"
  sleep 2
done
[[ $(identidad "$n") == "$sis" && $(sql "$n" "SELECT coalesce(sig.fn_esquema_local(),'central')") == "$n" &&
   $(sql "$n" 'SELECT count(*) FROM pg_subscription WHERE subenabled') == 0 ]] ||
  error 'Falló la verificación de identidad o de suscripciones del nodo reemplazado'
[[ $(sql "$n" "SELECT count(*) FROM pg_hba_file_rules WHERE file_name='/wal_archive/sigtec-mantenimiento.conf' AND auth_method='reject'") == 4 ]] ||
  error 'El nodo arrancó sin las reglas de mantenimiento'

}

reconstruir_y_validar() {
  local modo=$1 c datos esperado
  resincronizar "$n"
  esperado=$SIGTEC_PLAN_REFERENCIAS
  datos=$(for c in "${CAMPUS[@]}"; do huella_geo "$c" "$c"; done)
  if [[ $modo == original && $n != central ]]; then
    esperado=$(awk -v pref="$n." 'index($0,pref)!=1' <<<"$esperado")
    datos=$(awk -v pref="$n." 'index($0,pref)!=1' <<<"$datos")
    [[ $(huella_geo "$n" "$n") == "$SIGTEC_PLAN_REFS_ORIGINAL" ]] ||
      error "Cambió el contenido del propietario original $n"
  fi
  [[ $datos == "$esperado" ]] || error 'Cambió el contenido de un esquema propietario'
}

reconstruir() {

nueva_tli=$SIGTEC_PLAN_NUEVA
piso=$SIGTEC_PLAN_PISO sec_usuarios=$SIGTEC_PLAN_USUARIOS sec_estilos=$SIGTEC_PLAN_ESTILOS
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

reconstruir_y_validar pitr
bash "$RAIZ/scripts/respaldos/verificar_wal.sh" "$n" --rotar
[[ $(sql "$n" "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint") == "$nueva_tli" ]] ||
  error 'El nodo arrancó en una timeline distinta'
paso "Sustitución validada. Nodo=$n timeline=$nueva_tli volumen_original=$original"

}

case $fase in
  preparar) preparar;;
  parar) parar;;
  preservar) preservar;;
  transferir) transferir "$8";;
  arrancar) arrancar;;
  reconstruir) reconstruir;;
  validar-original)
    reconstruir_y_validar original
    [[ $(sql "$n" 'SELECT timeline_id FROM pg_control_checkpoint()') == "$SIGTEC_PLAN_ANTERIOR" ]] ||
      error 'La timeline del original reincorporado no coincide con el diario'
    bash "$RAIZ/scripts/respaldos/verificar_wal.sh" "$n" --rotar
    ;;
  *) error 'Etapa interna desconocida';;
esac
