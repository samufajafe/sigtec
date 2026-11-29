#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
origen=$1 nombre=$2
[[ $nombre =~ ^[0-9A-F]{24}(\.[0-9A-F]{8}\.backup)?$ || $nombre =~ ^[0-9A-F]{8}\.history$ ]]
sistema=$(pg_controldata "$PGDATA" | awk -F ': *' '/^Database system identifier:/ {print $2}')
[[ $sistema =~ ^[0-9]+$ ]]
directorio="/wal_archive/$sistema"
mkdir -p "$directorio"
destino="$directorio/$nombre"
if [[ -e $destino ]]; then
  cmp -s "$origen" "$destino" || { echo "WAL distinto con el mismo nombre: $nombre" >&2; exit 1; }
  exit 0
fi
temporal=$(mktemp "$directorio/$nombre.XXXXXXXX.tmp")
trap 'rm -f -- "$temporal"' EXIT
cp -- "$origen" "$temporal"
sync -f "$temporal"
mv -T -n -- "$temporal" "$destino"
cmp -s "$origen" "$destino"
sync -f "$directorio"
