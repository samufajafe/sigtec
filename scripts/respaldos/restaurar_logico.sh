#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
(( $# == 2 )) || error 'Uso: restaurar_logico.sh <nodo> <id>'
n=$1 id=$2
ruta=$(ruta_respaldo "$n" logicos "$id")
img=$(imagen "$n")
montar=(--mount "type=bind,source=$ruta,target=/respaldo,readonly")
docker run --rm --network none "${montar[@]}" --entrypoint bash "$img" -ceu '
  cd /respaldo
  grep -Fxq "nodo=$1" manifiesto
  grep -Fxq estado=verificado manifiesto
  diff -u SHA256SUMS <(sha256sum base.dump globales.sql)
  pg_restore --list base.dump >/dev/null
' -- "$n" >&2

cont=$(docker create --network none --label sigtec.operacion=logico --label "sigtec.nodo=$n" \
  -e POSTGRES_HOST_AUTH_METHOD=trust "${montar[@]}" "$img" postgres -c port=55432 -c listen_addresses= -c max_logical_replication_workers=0)
cont=${cont:0:12}
info "Restauración aislada $cont (base sigtec_restaurada, puerto interno 55432)"
docker start "$cont" >/dev/null
limite=$((SECONDS + 90))
# TCP está deshabilitado también en el servidor definitivo. Esperar el fin del init
# antes de usar el socket, para no entrar al servidor temporal del entrypoint.
while ! docker exec "$cont" bash -c '[[ $(cat /proc/1/comm) == postgres ]] && pg_isready -q -p 55432 -U postgres'; do
  if (( SECONDS >= limite )); then docker logs --tail 20 "$cont" >&2; error "Inicio fallido: $cont"; fi
  sleep 1
done
consulta_aislada "$cont" postgres postgres -c 'CREATE DATABASE sigtec_restaurada TEMPLATE template0'
if docker exec "$cont" grep -Fxq tipo=esquema /respaldo/manifiesto; then
  consulta_aislada "$cont" sigtec_restaurada postgres -c 'CREATE EXTENSION postgis; CREATE EXTENSION pgcrypto;'
fi
docker exec "$cont" bash -euo pipefail -c '
  pg_restore --list /respaldo/base.dump |
    sed -E "/[[:space:]]SCHEMA - public /s/^/;/" > /tmp/sigtec-restaurar.toc
  exec pg_restore -p 55432 -U postgres -d sigtec_restaurada \
    --use-list=/tmp/sigtec-restaurar.toc \
    --exit-on-error --single-transaction --no-owner --no-acl --no-tablespaces \
    --no-publications --no-subscriptions /respaldo/base.dump
'
consulta_aislada "$cont" sigtec_restaurada postgres -c \
  "SELECT 'Tablas restauradas: ' || count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema');" >&2
printf '%s\n' "$cont"
