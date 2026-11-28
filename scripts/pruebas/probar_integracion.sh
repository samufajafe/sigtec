#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
[[ $# == 0 ]] || error 'Uso: probar_integracion.sh'
laboratorio
printf 'Integración SIG-TEC %s\n' "$(date -Iseconds)"
prueba 'verificar_nodos.sh, con identidades y extensiones efectivas' bash "$RAIZ/scripts/verificar_nodos.sh"
for n in "${NODOS[@]}"; do
  prueba "$n: PostgreSQL 16 y PostGIS 3.4" iguales "$(sql "$n" "
    SELECT (current_setting('server_version_num')::int / 10000) || '|' ||
           split_part(postgis_full_version(),'\"',2) LIKE '16|3.4%';")" t
  prueba "$n: 8 vistas y 40 tablas geográficas de SIG-TEC" iguales "$(sql "$n" "
    SELECT (SELECT count(*) FROM pg_views WHERE schemaname='capas') || '|' ||
           (SELECT count(*) FROM pg_tables t JOIN sig.campus c ON c.codigo=t.schemaname
            WHERE t.tablename IN (SELECT capa_codigo FROM sig.capa));")" '8|40'
done
demo() {
  local campus=$1 rol=$2
  docker exec -i pg-central bash -ceu '
    export PGPASSWORD="$SIGTEC_LOGIN_PASSWORD"
    exec psql -XAtqw -v ON_ERROR_STOP=1 -h 127.0.0.1 -U sigtec_login -d "$POSTGRES_DB" -v u="$1" -v campus="$2" -v rol="$3"
  ' -- "${rol}_$campus" "$campus" "$3" <<'SQL'
\getenv clave SIGTEC_DEMO_PASSWORD
SELECT count(*) FROM auth.fn_login(:'u', :'clave') WHERE campus_codigo=:'campus' AND rol=:'rol';
SQL
}
for c in "${CAMPUS[@]}"; do
  prueba "$c: login demo editor y consulta válidos" iguales "$(demo "$c" editor editor)|$(demo "$c" consulta consulta)" '1|1'
done
prueba 'Replicación, vistas e IDs globales (prueba completa de Gabo)' bash "$PRUEBAS/probar_replicacion.sh"
prueba 'Replicación, vistas e IDs globales (prueba rápida de Gabo)' bash "$PRUEBAS/probar_replicacion.sh" --rapido
prueba 'Huellas geográficas, estilos, slots y workers tras las pruebas' bash "$RESP/resincronizar_nodo.sh" --verificar
prueba 'Auditoría 2PC de los seis nodos' bash "$RAIZ/scripts/recuperar_2pc.sh" auditar
if command -v python-qgis >/dev/null 2>&1; then
  prueba 'Pruebas PyQGIS sin interfaz con las vistas definitivas' python-qgis "$RAIZ/plugin/dev/pruebas_headless.py" --replicacion
elif command -v python-qgis.bat >/dev/null 2>&1; then
  prueba 'Pruebas PyQGIS sin interfaz con las vistas definitivas' python-qgis.bat "$RAIZ/plugin/dev/pruebas_headless.py" --replicacion
else
  printf 'PENDIENTE PyQGIS: desde OSGeo4W Shell, ejecutar python-qgis plugin/dev/pruebas_headless.py --replicacion\n'
fi
resultado
