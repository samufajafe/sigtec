#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/transacciones/python.sh"
exec "${PYTHON[@]}" "$COORDINADOR" "$@"
