#!/usr/bin/env bash
# Uso: crear_usuario.sh <usuario> <clave|--stdin> <campus> <editor|consulta> "<Nombre completo>"
set -euo pipefail
if [[ $# != 5 ]]; then
  sed -n '2p' "$0" >&2
  exit 2
fi
source "$(dirname "${BASH_SOURCE[0]}")/transacciones/python.sh"
if [[ $2 == --stdin ]]; then
  exec "${PYTHON[@]}" "$COORDINADOR" crear "$1" "$3" "$4" "$5"
fi
printf '%s' "$2" | "${PYTHON[@]}" "$COORDINADOR" crear "$1" "$3" "$4" "$5"
