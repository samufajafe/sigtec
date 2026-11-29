#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun.sh"
source "$RAIZ/scripts/respaldos/replicas.sh"
if [[ $# == 1 && $1 == --verificar ]]; then
  salud
  verificar_replicas
  exit
fi
[[ $# == 4 && $2 == --confirmar && $1 == "$3" && $4 == --escrituras-detenidas ]] ||
  error 'Uso: resincronizar_nodo.sh --verificar | <nodo> --confirmar <nodo> --escrituras-detenidas'
nodo_valido "$1"
source "$RAIZ/scripts/transacciones/python.sh"
exec "${PYTHON[@]}" "$COORDINADOR" resincronizar --confirmar "$1" --escrituras-detenidas
