#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
[[ $# == 0 ]] || error 'Uso: inventario.sh'
for n in "${NODOS[@]}"; do
  printf '\nNodo %s\n' "$n"
  docker run --rm --network none --entrypoint bash \
    --mount "type=bind,source=$(montaje "$n" /backups),target=/respaldos,readonly" \
    --mount "type=bind,source=$(montaje "$n" /wal_archive),target=/wal,readonly" \
    "$(imagen "$n")" -euo pipefail -c '
      du -sh /respaldos /wal
      for tipo in logicos fisicos; do
        d="/respaldos/$tipo"
        [[ -d $d ]] || continue
        for p in "$d"/*/; do
          [[ -d $p ]] || continue
          estado=incompleto
          if [[ -f "$p/manifiesto" && $p != *.partial/ ]] &&
             grep -Fxq estado=verificado "$p/manifiesto"; then estado=publicado; fi
          printf "%s %s " "$tipo" "$estado"
          du -sh "$p" | sed "s|/respaldos/$tipo/||"
        done
      done
      for d in /wal/*/; do
        [[ -d $d ]] || continue
        printf "WAL %s: " "$(basename "$d")"
        find "$d" -maxdepth 1 -regextype posix-extended -type f -regex ".*/[0-9A-F]{24}" -printf "." | wc -c
      done
      find /wal -maxdepth 2 -type f -name "*.tmp" -print
    '
done
printf '\nContenedores auxiliares\n'
docker ps -a --filter label=sigtec.operacion --format '{{.Names}} {{.Label "sigtec.operacion"}} {{.Status}}'
printf '\nVolúmenes auxiliares (tamaño según Docker)\n'
docker volume ls --filter label=sigtec.operacion --format '{{.Name}}'
docker system df --format '{{.Type}} {{.TotalCount}} {{.Size}}'
