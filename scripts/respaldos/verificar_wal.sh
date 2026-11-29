#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
uso='Uso: verificar_wal.sh <nodo|todos> [--rotar | --esperar WAL] [--timeout segundos]'
(( $# >= 1 )) || error "$uso"
seleccionar "$1"; shift
rotar=0 segmento= espera=45
case ${1:-} in
  --rotar) rotar=1; shift;;
  --esperar) [[ ${2:-} =~ ^[0-9A-F]{24}$ ]] || error "$uso"; segmento=$2; shift 2;;
esac
if (( $# != 0 )); then
  [[ $# == 2 && $1 == --timeout ]] || error "$uso"
  segundos "$2"; espera=$2
fi
[[ -z $segmento || ${#SELECCION[@]} == 1 ]] || error 'Seleccione un solo nodo para --esperar'
for n in "${SELECCION[@]}"; do
  info "pg-$n"
  sistema=$(identidad "$n")
  [[ $sistema =~ ^[0-9]+$ ]] || error 'Identidad PostgreSQL inválida'
  [[ $(sql "$n" 'SHOW archive_mode') == on ]] || error "archive_mode desactivado: $n"
  [[ $(sql "$n" 'SHOW archive_command') == *archivar_wal.sh* ]] || error 'Aplique el Compose actualizado antes de usar el archivo WAL por clúster'
  sql "$n" "SELECT name || '=' || setting FROM pg_settings WHERE name IN ('archive_mode','archive_command','archive_timeout','wal_level') ORDER BY name"
  buscado=$segmento
  if (( rotar )); then
    # Generar un registro previo garantiza trabajo real incluso en un nodo inactivo.
    sql "$n" "SELECT pg_logical_emit_message(false, 'sigtec_wal', 'verificacion')" >/dev/null
    buscado=$(sql "$n" 'SELECT pg_walfile_name(pg_switch_wal())')
    [[ $buscado =~ ^[0-9A-F]{24}$ ]] || error 'Nombre WAL inesperado'
  fi
  tam=$(sql "$n" "SELECT pg_size_bytes(current_setting('wal_segment_size'))")
  if [[ -n $buscado ]]; then
    limite=$((SECONDS + espera))
    until docker exec "pg-$n" bash -c '[[ -f "/wal_archive/$1/$2" ]] && [[ $(stat -c%s "/wal_archive/$1/$2") == "$3" ]]' -- "$sistema" "$buscado" "$tam"; do
      if (( SECONDS >= limite )); then
        sql "$n" 'SELECT row_to_json(a) FROM pg_stat_archiver a' >&2
        error "Timeout en pg-$n: WAL no archivado o de tamaño incorrecto ($buscado)"
      fi
      sleep 1
    done
    printf 'pg-%s WAL=%s\n' "$n" "$buscado"
  fi
  sql "$n" 'SELECT row_to_json(a) FROM pg_stat_archiver a'
  docker exec "pg-$n" bash -ceu '
    du -sh /wal_archive /backups
    find /backups /wal_archive -maxdepth 3 \( -name "*.partial" -o -name "*.tmp" \) -print
    [[ -d /wal_archive/$1 ]] && find "/wal_archive/$1" -maxdepth 1 -type f -regextype posix-extended \
      -regex ".*/[0-9A-F]{24}" -size "$2"c -print -quit | grep -q .
  ' -- "$sistema" "$tam" || error "Sin segmentos WAL completos en pg-$n/$sistema"
  [[ $(sql "$n" "SELECT coalesce(last_failed_time > coalesce(last_archived_time,'-infinity'), false) FROM pg_stat_archiver") == f ]] ||
    error "El archivador de pg-$n registra un fallo posterior al último éxito"
done
