#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
[[ $# == 0 ]] || error 'Uso: probar_respaldos.sh'
laboratorio
token=$(ident_prueba)
nombre="respaldo_$token"
pointid=$(punto "$nombre")
limpiar() {
  sql sancarlos "DELETE FROM sancarlos.puntos_interes WHERE id=$pointid AND nombre='$nombre'" >/dev/null
}
trap limpiar EXIT
prueba 'Registro de prueba y geometría replicados' esperar_punto "$nombre" 1
logicos=$(bash "$RESP/respaldo_logico.sh" todos)
prueba 'Respaldos lógicos de los seis nodos' iguales "$(wc -l <<<"$logicos")" 6
while read -r n id; do
  prueba "$n: manifiesto, SHA-256, catálogo y objetos globales" docker exec "pg-$n" bash -ceu '
    cd "/backups/logicos/$1"
    grep -Fxq estado=verificado manifiesto
    sha256sum --strict -c SHA256SUMS
    grep -q "^CREATE ROLE replicador" globales.sql
    pg_restore --list base.dump >/dev/null
  ' -- "$id"
done <<<"$logicos"

read -r n id <<<"$(printf '%s\n' "$logicos" | awk '$1=="sancarlos"')"
copia=$(bash "$RESP/restaurar_logico.sh" "$n" "$id")
prueba 'Restauración lógica completa: geometría, restricciones y funciones' iguales "$(consulta_aislada "$copia" sigtec_restaurada postgres -c "
  SELECT (SELECT count(*) FROM sancarlos.puntos_interes
      WHERE id=$pointid AND nombre='$nombre' AND ST_SRID(geom)=5367 AND ST_X(geom)=420000)
  || '|' || (SELECT count(*) FROM pg_constraint WHERE conrelid='sancarlos.puntos_interes'::regclass AND contype IN ('c','f','p'))
  || '|' || (to_regprocedure('sig.fn_campus_local()') IS NOT NULL)::text;")" '1|5|true'
prueba 'Copia lógica sin publicaciones ni suscripciones' iguales "$(consulta_aislada "$copia" sigtec_restaurada postgres -c '
  SELECT (SELECT count(*) FROM pg_subscription) + (SELECT count(*) FROM pg_publication);')" 0
prueba 'No se creó una base de restauración en el servidor activo' iguales "$(sql "$n" "SELECT count(*) FROM pg_database WHERE datname='sigtec_restaurada'")" 0

read -r n esquema <<<"$(bash "$RESP/respaldo_logico.sh" sancarlos --esquema sancarlos)"
copia_esq=$(bash "$RESP/restaurar_logico.sh" "$n" "$esquema")
prueba 'Restauración de esquema, catálogo dependiente y geometría' iguales "$(consulta_aislada "$copia_esq" sigtec_restaurada postgres -c "
  SELECT (SELECT count(*) FROM sancarlos.puntos_interes WHERE id=$pointid AND ST_IsValid(geom)) || '|' ||
         (to_regnamespace('cartago') IS NULL)::text;")" '1|true'
prueba 'Respaldo lógico inexistente rechazado' rechaza bash "$RESP/restaurar_logico.sh" sancarlos 19000101T000000Z-XXXXXXXX
corrupto="19000101T000000Z-${token:0:8}"
docker exec pg-sancarlos bash -ceu '
  cd /backups/logicos
  test ! -e "$2"
  cp -a -- "$1" "$2"
  printf danado > "$2/base.dump"
' -- "$id" "$corrupto"
prueba 'Respaldo lógico corrupto rechazado' rechaza bash "$RESP/restaurar_logico.sh" sancarlos "$corrupto"
docker stop "$copia" "$copia_esq" >/dev/null

fisicos=$(bash "$RESP/respaldo_fisico.sh" todos)
prueba 'Respaldos físicos de los seis nodos' iguales "$(wc -l <<<"$fisicos")" 6
while read -r n id; do
  prueba "$n: manifiesto y pg_verifybackup" bash "$RESP/respaldo_fisico.sh" "$n" --verificar "$id"
done <<<"$fisicos"
incompleto="19000102T000000Z-${token:0:8}"
docker exec pg-sancarlos mkdir "/backups/fisicos/$incompleto"
prueba 'Respaldo físico incompleto rechazado al verificar' rechaza bash "$RESP/respaldo_fisico.sh" sancarlos --verificar "$incompleto"
prueba 'Directorio incompleto excluido del listado' rechaza grep -Fxq "$incompleto" < <(bash "$RESP/respaldo_fisico.sh" sancarlos --listar)
prueba 'Archivado efectivo en los seis nodos tras rotación' bash "$RESP/verificar_wal.sh" todos --rotar
prueba 'Timeout al pedir un segmento ausente' rechaza bash "$RESP/verificar_wal.sh" sancarlos --esperar FFFFFFFFFFFFFFFFFFFFFFFF --timeout 2
resultado
