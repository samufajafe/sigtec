"""Acceso común al laboratorio Docker y directorio de estado."""
import json
import os
from pathlib import Path
import re
import subprocess

RAIZ = Path(__file__).resolve().parents[2]
ESTADO = Path(os.environ.get("SIGTEC_ESTADO", RAIZ / ".sigtec")).resolve()
CAMPUS = ("cartago", "sanjose", "sancarlos", "alajuela", "limon")
NODOS = ("central", *CAMPUS)
BASH = os.environ.get("SIGTEC_BASH_EXE", "bash")
ENV_DOCKER = {**os.environ, "MSYS_NO_PATHCONV": "1", "MSYS2_ARG_CONV_EXCL": "*"}


class Error(RuntimeError):
    pass


def docker(args, entrada=None, tiempo=20):
    return subprocess.run(
        ["docker", *args], input=entrada, capture_output=True, timeout=tiempo,
        check=True, env=ENV_DOCKER,
    ).stdout.decode("utf-8").strip()


def pg(nodo, orden, copia=None):
    cont, puerto, usuario, base = copia or (f"pg-{nodo}", "5432", "", "")
    try:
        return docker(["exec", "-i", cont, "bash", "-c",
                       'export PGOPTIONS="-c statement_timeout=10000 -c lock_timeout=5000" PGCLIENTENCODING=UTF8; '
                       'exec psql -XqtA -v ON_ERROR_STOP=1 -p "$1" '
                       '-U "${2:-$POSTGRES_USER}" -d "${3:-$POSTGRES_DB}"',
                       "--", puerto, usuario, base], orden.encode("utf-8"))
    except subprocess.TimeoutExpired:
        raise Error(f"{nodo}: timeout de psql") from None
    except subprocess.CalledProcessError as exc:
        if re.search(rb"ERROR:\s+PTC01(?:\r?\n|$)", exc.stderr or b""):
            raise Error(f"{nodo}: preparación cancelada por ROLLBACK durable") from None
        raise Error(f"{nodo}: Docker/psql rechazó la operación (salida {exc.returncode})") from None


def inspeccionar(*nombres):
    return json.loads(docker(["inspect", "--type", "container", *nombres]))


def topologia(nodos=NODOS):
    resultados = {}
    datos = inspeccionar(*(f"pg-{n}" for n in nodos))
    for nodo, cont in zip(nodos, datos):
        labels = cont["Config"]["Labels"]
        env = dict(x.split("=", 1) for x in cont["Config"]["Env"] if "=" in x)
        mounts = {x["Destination"]: x for x in cont["Mounts"]}
        try:
            original = mounts["/var/lib/postgresql/data"]
            wal, respaldos = (mounts[r] for r in ("/wal_archive", "/backups"))
            meta = {
                "proyecto": labels["com.docker.compose.project"],
                "servicio": labels["com.docker.compose.service"],
                "imagen": cont["Image"], "volumen": original["Name"],
                "wal": wal["Source"], "respaldos": respaldos["Source"],
                "usuario": env["POSTGRES_USER"], "base": env["POSTGRES_DB"],
            }
            if (meta["servicio"] != f"pg-{nodo}" or
                    [original["Type"], wal["Type"], respaldos["Type"]] != ["volume", "bind", "bind"] or
                    not re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_]{0,62}", meta["usuario"]) or
                    not re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_]{0,62}", meta["base"]) or
                    any("," in meta[k] or "\n" in meta[k] for k in ("wal", "respaldos"))):
                raise ValueError()
        except (KeyError, ValueError):
            raise Error(f"{nodo}: metadatos Docker fuera del layout SIG-TEC") from None
        resultados[nodo] = (meta, cont["State"])
    if len({m["proyecto"] for m, _ in resultados.values()}) != 1:
        raise Error("Los nodos corresponden a proyectos Compose diferentes")
    return resultados


def laboratorio():
    top = topologia()
    red = json.loads(docker(["network", "inspect", "sigtec_net"]))[0]
    if (any(m["proyecto"] != "sigtec-respaldos-lab" for m, _ in top.values()) or
            red["Labels"].get("com.docker.compose.project") != "sigtec-respaldos-lab"):
        raise Error("La inyección de fallos solo está disponible en sigtec-respaldos-lab")
    vol = json.loads(docker(["volume", "inspect", *(m["volumen"] for m, _ in top.values())]))
    if any(v["Labels"].get("com.docker.compose.project") != "sigtec-respaldos-lab" for v in vol):
        raise Error("Todos los volúmenes operativos deben pertenecer al laboratorio")
