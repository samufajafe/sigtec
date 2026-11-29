#!/usr/bin/env bash
# Se carga después de comun.sh.
sub_datos="'sub_central_cartago','sub_central_sanjose','sub_central_sancarlos','sub_central_alajuela','sub_central_limon',
  'sub_cartago_global','sub_sanjose_global','sub_sancarlos_global','sub_alajuela_global','sub_limon_global'"

filtro_sub() {
  local objetivo=$1
  if [[ $objetivo == central ]]; then
    printf "%s" "$sub_datos,'sub_cartago_estilos','sub_sanjose_estilos','sub_sancarlos_estilos','sub_alajuela_estilos','sub_limon_estilos'"
  else
    printf "%s" "$sub_datos,'sub_${objetivo}_estilos'"
  fi
}

pausar_replicas() {
  local objetivo=$1 espera=$((SECONDS + 45)) n filtro
  filtro=$(filtro_sub "$objetivo")
  for n in "${NODOS[@]}"; do
    pg "$n" <<SQL
SELECT format('ALTER SUBSCRIPTION %I DISABLE',subname)
FROM pg_subscription WHERE subdbid=(SELECT oid FROM pg_database WHERE datname=current_database())
  AND subname IN ($filtro) AND subenabled
\gexec
SQL
  done
  for n in "${NODOS[@]}"; do
    until [[ $(sql "$n" "SELECT count(*) FROM pg_stat_subscription WHERE pid IS NOT NULL AND subname IN ($filtro)") == 0 ]]; do
      (( SECONDS < espera )) || error "Workers SIG-TEC aún activos en $n"
      sleep 1
    done
  done
}

limpiar_slots_sync() {
  # Los slots de copia inicial se identifican por OID de esta suscripción
  # y system_identifier del suscriptor, además de BD, plugin y patrón exacto.
  local subscriptor=$1 pub=$2 sub=$3 datos oid sistema
  datos=$(sql "$subscriptor" "SELECT oid FROM pg_subscription WHERE subname='$sub' AND
    subdbid=(SELECT oid FROM pg_database WHERE datname=current_database())")
  [[ -n $datos ]] || return 0
  oid=$datos
  sistema=$(identidad "$subscriptor")
  [[ $oid =~ ^[0-9]+$ && $sistema =~ ^[0-9]+$ ]] || error 'Identidad de slot inválida'
  [[ $(sql "$pub" "SELECT count(*) FROM pg_replication_slots WHERE
    database=current_database() AND plugin='pgoutput' AND
    slot_name ~ '^pg_${oid}_sync_[0-9]+_${sistema}$' AND active") == 0 ]] ||
    error "Slots de copia aún activos: $sub ($pub)"
  sql "$pub" "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE
    database=current_database() AND plugin='pgoutput' AND slot_name ~ '^pg_${oid}_sync_[0-9]+_${sistema}$'" >/dev/null
}

limpiar_copias_pendientes() {
  local objetivo=$1 n
  for n in "${CAMPUS[@]}"; do
    limpiar_slots_sync central "$n" "sub_central_$n"
    limpiar_slots_sync "$n" central "sub_${n}_global"
    if [[ $n == "$objetivo" || $objetivo == central ]]; then
      limpiar_slots_sync "$n" central "sub_${n}_estilos"
    fi
  done
}

huella_geo() {
  local n=$1 campus=${2:-} funcion=pg filtro=
  if [[ $n == copia ]]; then funcion=pg_copia; fi
  if [[ -n $campus ]]; then nodo_valido "$campus"; filtro="AND t.schemaname='$campus'"; fi
  "$funcion" "$n" <<SQL
SET TimeZone='UTC';
SET extra_float_digits=3;
SELECT format(
  'SELECT %L || count(*) || %L || encode(sha256(convert_to(coalesce(string_agg(encode(sha256(convert_to(row_to_json(r)::text, %L)), %L), %L ORDER BY r.id), %L), %L)), %L) FROM %I.%I r',
  t.schemaname || '.' || t.tablename || '|', '|', 'UTF8', 'hex', '', '', 'UTF8', 'hex', t.schemaname, t.tablename)
FROM pg_tables t JOIN sig.campus c ON c.codigo = t.schemaname
WHERE t.tablename IN (SELECT capa_codigo FROM sig.capa) $filtro
ORDER BY t.schemaname,t.tablename
\gexec
SQL
}

huella_estilos() {
  sql "$1" "SELECT count(*) || '|' || encode(sha256(convert_to(coalesce(string_agg(
   encode(sha256(convert_to(row_to_json(s)::text,'UTF8')),'hex'),'' ORDER BY s.id),''),'UTF8')),'hex')
   FROM public.layer_styles s"
}

desmontar_estilos() {
  local objetivo=$1 c sub
  for c in "${CAMPUS[@]}"; do
    [[ $objetivo == central || $c == "$objetivo" ]] || continue
    sub="sub_${c}_estilos"
    pg "$c" -v sub="$sub" <<'SQL'
SELECT format('ALTER SUBSCRIPTION %I SET (slot_name = NONE)', subname),
       format('DROP SUBSCRIPTION %I', subname)
FROM pg_subscription WHERE subname=:'sub'
  AND subdbid=(SELECT oid FROM pg_database WHERE datname=current_database())
\gexec
SQL
    [[ $(sql central "SELECT count(*) FROM pg_replication_slots WHERE slot_name='$sub'
      AND (active OR database IS DISTINCT FROM current_database() OR plugin IS DISTINCT FROM 'pgoutput')") == 0 ]] ||
      error "El slot $sub no puede eliminarse con seguridad"
    sql central "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
      WHERE slot_name='$sub' AND NOT active AND database=current_database() AND plugin='pgoutput'" >/dev/null
    sql "$c" 'TRUNCATE public.layer_styles' >/dev/null
  done
}

errores_suscripciones() {
  local n=$1 nuevas=$2
  sql "$n" "SELECT s.subname || '=' ||
    CASE WHEN s.subname IN ($nuevas) THEN '0/0'
         ELSE coalesce(t.apply_error_count,0) || '/' || coalesce(t.sync_error_count,0) END
    FROM pg_subscription s LEFT JOIN pg_stat_subscription_stats t ON t.subid=s.oid
    WHERE s.subname IN ($(filtro_sub central)) ORDER BY s.subname"
}

verificar_replicas() {
  local timeout=${SIGTEC_REPL_TIMEOUT:-180} n c sub esperado publicador ref estilos estado errores
  segundos "$timeout"
  local espera=$((SECONDS + timeout)) nuevas='NULL' i=0 previos
  local errores_antes=()
  # Los contadores son acumulativos. Las suscripciones recién creadas sí
  # deben partir de cero. En las demás medimos cambios durante la revisión.
  if [[ -n ${1:-} ]]; then nuevas=$(filtro_sub "$1"); fi
  for n in "${NODOS[@]}"; do errores_antes+=("$(errores_suscripciones "$n" "$nuevas")"); done
  while (( SECONDS < espera )); do
    local completo=1
    for c in "${CAMPUS[@]}"; do
      for n in central "$c"; do
        if [[ $n == central ]]; then
          sub="sub_central_$c"; esperado=8; publicador=$c
        else
          sub="sub_${c}_global"; esperado=32; publicador=central
        fi
        estado=$(sql "$n" "SELECT count(*) FROM pg_subscription s
          WHERE s.subname='$sub' AND s.subenabled AND s.subslotname='$sub'
          AND (SELECT count(*) FROM pg_subscription_rel WHERE srsubid=s.oid AND srsubstate='r')=$esperado
          AND EXISTS(SELECT FROM pg_stat_subscription st WHERE st.subid=s.oid AND st.pid IS NOT NULL AND st.relid IS NULL)")
        [[ $estado == 1 ]] && [[ $(sql "$publicador" "SELECT count(*) FROM pg_replication_slots
          WHERE slot_name='$sub' AND database=current_database() AND active AND wal_status IS DISTINCT FROM 'lost'") == 1 ]] || completo=0
      done
      sub="sub_${c}_estilos"
      estado=$(sql "$c" "SELECT count(*) FROM pg_subscription s
        WHERE s.subname='$sub' AND s.subenabled AND s.subslotname='$sub'
        AND (SELECT count(*) FROM pg_subscription_rel WHERE srsubid=s.oid AND srsubstate='r')=1
        AND EXISTS(SELECT FROM pg_stat_subscription st WHERE st.subid=s.oid AND st.pid IS NOT NULL AND st.relid IS NULL)")
      [[ $estado == 1 ]] && [[ $(sql central "SELECT count(*) FROM pg_replication_slots
        WHERE slot_name='$sub' AND database=current_database() AND active AND wal_status IS DISTINCT FROM 'lost'") == 1 ]] || completo=0
    done
    (( completo )) && break
    sleep 2
  done
  (( completo )) || error 'Suscripciones/slots sin estado activo y tablas listas'
  local divergentes geo est
  while :; do
    divergentes=()
    ref=$(huella_geo central)
    [[ $(wc -l <<<"$ref") == 40 ]] || error 'Se esperaban 40 tablas geográficas'
    estilos=$(huella_estilos central)
    for n in "${CAMPUS[@]}"; do
      geo=$(huella_geo "$n"); est=$(huella_estilos "$n")
      if [[ $geo != "$ref" || $est != "$estilos" ]]; then divergentes+=("$n"); fi
    done
    (( ${#divergentes[@]} == 0 )) && break
    (( SECONDS < espera )) || error "Contenido geográfico o estilos divergentes: ${divergentes[*]}"
    sleep 2
  done
  for n in "${NODOS[@]}"; do
    errores=$(errores_suscripciones "$n" 'NULL')
    [[ $errores == "${errores_antes[i]}" ]] ||
      error "Cambió el contador de aplicación/copia en $n. Antes: ${errores_antes[i]}. Ahora: $errores"
    previos=$(sed '/=0\/0$/d' <<<"${errores_antes[i]}")
    if [[ -n $previos ]]; then info "$n: contadores históricos sin cambios ($previos)"; fi
    info "$n: slots/workers, 40 huellas geográficas y estilos coinciden"
    i=$((i + 1))
  done
}

resincronizar() {
  local n=$1
  segundos "${SIGTEC_REPL_TIMEOUT:-180}"
  salud
  pausar_replicas "$n"
  limpiar_copias_pendientes "$n"
  desmontar_estilos "$n"
  local superusuario db
  superusuario=$(propietario central); db=$(base central)
  bash "$RAIZ/scripts/configurar_replicacion.sh" remontar
  PG_SUPERUSER=$superusuario SIGTEC_DB=$db bash "$RAIZ/scripts/configurar_estilos.sh"
  verificar_replicas "$n"
}
