"""Ejecuta una única fase tras el registro durable de su PID."""
import json
import os
import subprocess
import sys

from entorno_sigtec import ESTADO

if __name__ == "__main__":
    if sys.stdin.buffer.readline() != b"ejecutar\n":
        sys.exit(1)
    op = json.loads((ESTADO / "mantenimiento").read_text(encoding="utf-8"))
    if op["id"] != os.environ.get("SIGTEC_ADMIN_ID") or op.get("hijo") != os.getpid():
        sys.exit(1)
    sys.exit(subprocess.run(sys.argv[1:], check=False).returncode)
