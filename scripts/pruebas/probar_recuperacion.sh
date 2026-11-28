#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
source "$RESP/replicas.sh"

probar_central() {
  local token etiqueta registro_a registro_b objetivo id n tli copia antes=() i c
  token=$(ident_prueba)
  etiqueta="pitr_estilo_$token"
  for c in "${CAMPUS[@]}"; do antes+=("$(huella_geo "$c" "$c")"); done
  read -r n id <<<"$(bash "$RESP/respaldo_fisico.sh" central)"
  id_valido "$id"
  tli=$(sql central "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint")
  registro_a=$(sql central "INSERT INTO public.layer_styles(f_table_schema,f_table_name,stylename,styleqml,useasdefault)
    VALUES ('capas','$etiqueta','estilo A','<qgis/>',true) RETURNING id")
  objetivo=$(sql central "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')")
  sleep 1
  registro_b=$(sql central "INSERT INTO public.layer_styles(f_table_schema,f_table_name,stylename,styleqml,useasdefault)
    VALUES ('capas','$etiqueta','estilo B','<qgis/>',false) RETURNING id")
  printf 'Central base=%s timeline=%s objetivo=%s estilo A=%s B=%s marcador=%s\n' \
    "$id" "$tli" "$objetivo" "$registro_a" "$registro_b" "$etiqueta"
  prueba 'Central: WAL archivado posterior al respaldo base' bash "$RESP/verificar_wal.sh" central --rotar
  if (( FAIL != 0 )); then resultado; fi
  copia=$(bash "$RESP/recuperar_pitr.sh" aislar central "$id" "$objetivo" "$tli")
  printf 'Copia PITR %s\n' "$copia"
  prueba 'Central: la copia aislada conserva el estilo A y excluye B' iguales \
    "$(consulta_aislada "$copia" "$(base central)" "$(propietario central)" -c "
     SELECT count(*) FILTER (WHERE id=$registro_a) || '|' || count(*) FILTER (WHERE id=$registro_b)
     FROM public.layer_styles WHERE f_table_name='$etiqueta'")" '1|0'
  if (( FAIL != 0 )); then resultado; fi
  prueba 'Central: promoción de la copia validada' bash "$RESP/recuperar_pitr.sh" promover "$copia"
  if (( FAIL != 0 )); then resultado; fi
  prueba 'Central: sustitución y reconstrucción de las cinco suscripciones de estilos' \
    bash "$RESP/recuperar_pitr.sh" sustituir central "$copia" --confirmar central --escrituras-detenidas
  if (( FAIL != 0 )); then resultado; fi
  for n in "${NODOS[@]}"; do
    prueba "$n: estilo A visible y B ausente tras restaurar el central" iguales \
      "$(sql "$n" "SELECT count(*) FILTER (WHERE id=$registro_a) || '|' || count(*) FILTER (WHERE id=$registro_b)
                   FROM public.layer_styles WHERE f_table_name='$etiqueta'")" '1|0'
  done
  i=0
  for c in "${CAMPUS[@]}"; do
    prueba "$c: las ocho capas propietarias conservaron su contenido" iguales "$(huella_geo "$c" "$c")" "${antes[i]}"
    i=$((i + 1))
  done
  prueba 'Central: auditoría 2PC posterior a PITR' bash "$RAIZ/scripts/recuperar_2pc.sh" auditar
  sql central "DELETE FROM public.layer_styles WHERE id=$registro_a AND f_table_name='$etiqueta'"
  resultado
}

modo=${1:-}
case $modo in
  --solo-aislado) [[ $# == 1 ]] || error 'Uso inválido';;
  --sustituir) [[ $# == 3 && $2 == --confirmar && ( $3 == sancarlos || $3 == central ) ]] || error 'Confirme el destino sancarlos o central';;
  *) error 'Uso: probar_recuperacion.sh --solo-aislado | --sustituir --confirmar <sancarlos|central>';;
esac
laboratorio
if [[ $modo == --sustituir && $3 == central ]]; then
  probar_central
  exit
fi
token=$(ident_prueba)
a="pitr_a_$token" b="pitr_b_$token" c="pitr_c_$token"
printf 'Marcadores A=%s B=%s C=%s\n' "$a" "$b" "$c"
n=sancarlos
antes_estilos=$(huella_estilos central)
otras=()
for x in cartago sanjose alajuela limon; do otras+=("$(huella_geo "$x" "$x")"); done
read -r n id <<<"$(bash "$RESP/respaldo_fisico.sh" "$n")"
id_valido "$id"
tli=$(sql "$n" "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()),8))::bit(32)::bigint")
printf 'Base %s %s, timeline %s\n' "$n" "$id" "$tli"
prueba 'A y B todavía ausentes después del respaldo base' iguales "$(puntos "$n" "$a")|$(puntos "$n" "$b")" '0|0'
ida=$(punto "$a")
objetivo=$(sql "$n" "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')")
sleep 1
idb=$(punto "$b")
printf 'A=%s objetivo=%s B=%s\n' "$ida" "$objetivo" "$idb"
prueba 'A llegó a todas las réplicas' esperar_punto "$a" 1
prueba 'B llegó a todas las réplicas' esperar_punto "$b" 1
prueba 'Archivó WAL generado después de la base' bash "$RESP/verificar_wal.sh" "$n" --rotar
prueba 'Objetivo sin zona explícita rechazado' rechaza bash "$RESP/recuperar_pitr.sh" aislar "$n" "$id" '2099-01-01T00:00:00' "$tli"
prueba 'Objetivo anterior al respaldo rechazado' rechaza bash "$RESP/recuperar_pitr.sh" aislar "$n" "$id" '1990-01-01T00:00:00Z' "$tli"
prueba 'WAL insuficiente para el objetivo rechazado' rechaza_con \
  'recovery ended before configured recovery target was reached' \
  bash "$RESP/recuperar_pitr.sh" aislar "$n" "$id" '2099-01-01T00:00:00Z' "$tli" --timeout 35

danado="19000201T000000Z-${token:0:8}"
docker exec "pg-$n" bash -ceu '
 cd /backups/fisicos
 test ! -e "$2"
 cp -a "$1" "$2"
 printf X >> "$2/datos/postgresql.conf"
' -- "$id" "$danado"
prueba 'Respaldo físico dañado rechazado por pg_verifybackup' rechaza_con 'postgresql.conf' \
  bash "$RESP/recuperar_pitr.sh" aislar "$n" "$danado" "$objetivo" "$tli"
docker exec "pg-$n" bash -ceu '[[ $1 =~ ^19000201T000000Z-[a-f0-9]{8}$ ]]; rm -rf -- "/backups/fisicos/$1"' -- "$danado"

x=limon
origen=$(montaje "$n" /backups)
destino=$(montaje "$x" /backups)
docker run --rm --network none --entrypoint bash \
  --mount "type=bind,source=$origen,target=/origen,readonly" \
  --mount "type=bind,source=$destino,target=/destino" "$(imagen "$n")" -ceu '
   mkdir -p /destino/fisicos
   test ! -e "/destino/fisicos/$1"
   cp -a "/origen/fisicos/$1" "/destino/fisicos/$1"
  ' -- "$id"
prueba 'Respaldo presente pero perteneciente a un nodo distinto rechazado' rechaza \
  bash "$RESP/recuperar_pitr.sh" aislar "$x" "$id" "$objetivo" "$tli"
docker exec "pg-$x" bash -ceu '[[ $1 =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{8}$ ]];
 grep -Fxq nodo=sancarlos "/backups/fisicos/$1/manifiesto"; rm -rf -- "/backups/fisicos/$1"' -- "$id"

if [[ $modo == --sustituir ]]; then
  sql "$n" "DELETE FROM capas.puntos_interes WHERE id=$ida AND nombre='$a'"
  prueba 'Pérdida simulada de A confirmada en los seis nodos' esperar_punto "$a" 0
fi
copia=$(bash "$RESP/recuperar_pitr.sh" aislar "$n" "$id" "$objetivo" "$tli")
pg_copia() { consulta_aislada "$copia" "$(base "$n")" "$(propietario "$n")" "$@"; }
printf 'Copia PITR %s\n' "$copia"
prueba 'PITR pausó al alcanzar el objetivo' iguales "$(pg_copia -c "SELECT pg_get_wal_replay_pause_state()")" paused
prueba 'PITR recuperó A con geometría y excluyó B' iguales "$(pg_copia -c "
 SELECT count(*) FILTER (WHERE id=$ida AND nombre='$a' AND ST_SRID(geom)=5367 AND ST_X(geom)=420000)
    || '|' || count(*) FILTER (WHERE id=$idb OR nombre='$b')
 FROM sancarlos.puntos_interes")" '1|0'
prueba 'PITR aislado sin workers lógicos ni red activa' iguales "$(pg_copia -c "SELECT count(*) FROM pg_stat_subscription WHERE pid IS NOT NULL")|$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$copia")" '0|none'
docker logs --tail 35 "$copia" 2>&1
if (( FAIL != 0 )); then resultado; fi
if [[ $modo == --solo-aislado ]]; then
  prueba 'Nodo activo conservó A y B durante PITR aislado' iguales "$(puntos "$n" "$a")|$(puntos "$n" "$b")" '1|1'
  docker stop "$copia" >/dev/null
  sql "$n" "DELETE FROM sancarlos.puntos_interes WHERE (id=$ida AND nombre='$a') OR (id=$idb AND nombre='$b')"
  resultado
  exit
fi
prueba 'Promoción deliberada de la copia' bash "$RESP/recuperar_pitr.sh" promover "$copia"
prueba 'Sustitución sin confirmación rechazada' rechaza bash "$RESP/recuperar_pitr.sh" sustituir "$n" "$copia" --confirmar limon --escrituras-detenidas
prueba 'Sustitución verificada, resincronización y WAL de la nueva timeline' \
  bash "$RESP/recuperar_pitr.sh" sustituir "$n" "$copia" --confirmar "$n" --escrituras-detenidas
if (( FAIL != 0 )); then resultado; fi
prueba 'A recuperado en los seis nodos' esperar_punto "$a" 1
prueba 'B ausente en los seis nodos' esperar_punto "$b" 0
i=0
for x in cartago sanjose alajuela limon; do
  prueba "Ocho capas propietarias de $x intactas" iguales "$(huella_geo "$x" "$x")" "${otras[i]}"
  i=$((i + 1))
done
prueba 'Estilos institucionales conservados' iguales "$(huella_estilos central)" "$antes_estilos"
idc=$(punto "$c")
printf 'Nueva edición C=%s\n' "$idc"
prueba 'Nueva edición por vista asignó ID mayor que A y B' test "$idc" -gt "$idb"
prueba 'Nueva edición por vista replicada en los seis nodos' esperar_punto "$c" 1
prueba 'Comprobación final de contenido, slots, workers y estilos' bash "$RESP/resincronizar_nodo.sh" --verificar
prueba 'Auditoría 2PC tras la sustitución' bash "$RAIZ/scripts/recuperar_2pc.sh" auditar
resultado
