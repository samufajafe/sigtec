#!/usr/bin/env bash
# Se carga desde los puntos de entrada Bash.
COORDINADOR=$(dirname "${BASH_SOURCE[0]}")/coordinador_2pc.py
PYTHON=(python3)
export PYTHONUTF8=1
if [[ ${OSTYPE:-} == msys* ]]; then
  if command -v py >/dev/null 2>&1; then PYTHON=(py -3); fi
  COORDINADOR=$(cygpath -w "$COORDINADOR")
  export SIGTEC_BASH_EXE
  SIGTEC_BASH_EXE=$(cygpath -w "$BASH")
fi
