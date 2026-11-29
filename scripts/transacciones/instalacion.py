"""Vincula el diario local a la topología y las identidades de PostgreSQL."""
from datetime import datetime, timezone
import hashlib
import json
import os
import re
import subprocess
import sys
import uuid

from entorno_sigtec import ESTADO, NODOS, RAIZ, Error, docker, pg, topologia

CONSULTA = """
SELECT json_build_object(
    'sistema', (SELECT system_identifier::text FROM pg_control_system()),
    'version', current_setting('server_version_num')::int / 10000,
    'nodo', coalesce(sig.fn_esquema_local(),'central'),
    'base', current_database(), 'usuario', current_user,
    'autorizado', (SELECT json_build_array(despliegue,directorio) FROM transacciones.instalacion),
    'preparadas', ARRAY(SELECT gid FROM pg_prepared_xacts ORDER BY gid),
    'recibos', ARRAY(SELECT gid FROM transacciones.comprobante ORDER BY gid));
"""


def directorio():
    return hashlib.sha256(os.path.normcase(str(ESTADO)).encode("utf-8")).hexdigest()


def autorizacion(bd):
    fila = bd.execute("SELECT despliegue,directorio FROM instalacion WHERE unica=1").fetchone()
    if not fila:
        raise Error("Diario sin instalación autorizada. Ejecute inicializar desde el estado original")
    if fila["directorio"] != directorio():
        raise Error("Directorio de estado no autorizado para este diario")
    if not re.fullmatch(r"[a-f0-9]{32}", fila["despliegue"]):
        raise Error("Identidad del diario inválida")
    return list(fila)


def registro(bd, nodo):
    autorizacion(bd)
    fila = bd.execute("SELECT metadatos FROM nodo_administrado WHERE nodo=?", (nodo,)).fetchone()
    if not fila:
        raise Error(f"{nodo}: identidad no registrada. Ejecute inicializar")
    return json.loads(fila[0])


def cotejar_docker(bd, nodo, meta):
    conocido = registro(bd, nodo)
    def comparable(k, v):
        if k not in ("wal", "respaldos") or not v:
            return v
        if os.name == "nt":
            v = re.sub(r"^/run/desktop/mnt/host/([a-zA-Z])/", r"\1:/", v.replace("\\", "/"))
            return os.path.normcase(v)
        return v

    incompatibles = [k for k in meta if comparable(k, meta[k]) != comparable(k, conocido.get(k))]
    if incompatibles:
        raise Error(f"{nodo}: configuración distinta de la registrada ({', '.join(incompatibles)})")
    return conocido


def leer_pg(nodo, meta, copia=None):
    actual = json.loads(pg(nodo, CONSULTA, copia))
    if (actual["version"] != 16 or actual["nodo"] != nodo or
            actual["base"] != meta["base"] or actual["usuario"] != meta["usuario"] or
            not re.fullmatch(r"[0-9]+", actual["sistema"])):
        raise Error(f"{nodo}: identidad PostgreSQL incompatible")
    return actual


def comprobar_evidencias(bd, nodo, actual):
    conocidos = {r["gid"]: r for r in bd.execute("""
        SELECT p.gid,p.estado AS participante,o.decision,o.estado AS global
        FROM participante p JOIN operacion o ON o.id=p.id WHERE p.nodo=?
    """, (nodo,))}
    recibos = set(actual["recibos"])
    problemas = []
    for gid in actual["preparadas"]:
        if gid not in conocidos:
            problemas.append((gid, "GID sin registro local"))
        elif conocidos[gid]["global"] in ("COMMITTED", "ROLLED_BACK"):
            problemas.append((gid, "GID preparado contradice un estado final"))
    for gid in recibos:
        if gid not in conocidos:
            problemas.append((gid, "comprobante sin registro de coordinación"))
        elif conocidos[gid]["decision"] != "COMMIT":
            problemas.append((gid, "comprobante sin decisión COMMIT durable"))
    for gid, r in conocidos.items():
        if (r["decision"] == "COMMIT" and
                (r["participante"] == "COMMITTED" or r["global"] == "COMMITTED") and gid not in recibos):
            problemas.append((gid, "falta comprobante de operación confirmada, contradice COMMIT"))
    if problemas:
        raise Error("\n".join(f"{nodo}: {motivo}: {gid!r}" for gid, motivo in problemas))


def validar(bd, omitidos=(), permitir_detenidos=()):
    esperado = autorizacion(bd)
    top = topologia()
    for nodo in NODOS:
        meta, estado = top[nodo]
        registro_nodo = cotejar_docker(bd, nodo, meta)
        if nodo in omitidos or (nodo in permitir_detenidos and not estado["Running"]):
            continue
        actual = leer_pg(nodo, meta)
        if actual["sistema"] != registro_nodo["sistema"] or actual["autorizado"] != esperado:
            raise Error(f"{nodo}: instalación o coordinador no autorizado")
        comprobar_evidencias(bd, nodo, actual)
    return top


def validar_copia(bd, nodo, copia):
    meta = registro(bd, nodo)
    actual = leer_pg(nodo, meta, copia)
    if actual["sistema"] != meta["sistema"] or actual["autorizado"] != autorizacion(bd):
        raise Error(f"{nodo}: la copia PITR precede al registro de instalación o pertenece a otra identidad")
    comprobar_evidencias(bd, nodo, actual)


def inicializar(bd, auditar, actualizar=False):
    top = topologia()
    local = bd.execute("SELECT 1 FROM instalacion").fetchone()
    if local:
        esperado = autorizacion(bd)
    else:
        esperado = [uuid.uuid4().hex, directorio()]
    orden = (RAIZ / "sql/transacciones/01_comprobantes.sql").read_text(encoding="utf-8")
    leidos = {}
    for nodo in NODOS:
        meta, _ = top[nodo]
        # Consultar primero la marca existente. El DDL de migración se aplica
        # exclusivamente sobre un nodo aún sin la tabla de instalación.
        if pg(nodo, "SELECT to_regclass('transacciones.instalacion') IS NOT NULL;") == "f":
            pg(nodo, orden)
        actual = leer_pg(nodo, meta)
        if actual["autorizado"] not in (None, esperado):
            raise Error(f"{nodo}: coordinador no autorizado, conserve el diario original")
        fila = bd.execute("SELECT 1 FROM nodo_administrado WHERE nodo=?", (nodo,)).fetchone()
        if fila:
            anterior = registro(bd, nodo)
            if anterior["sistema"] != actual["sistema"]:
                raise Error(f"{nodo}: un clúster nuevo no puede sustituir la identidad registrada")
            if actualizar:
                fijos = ("proyecto", "servicio", "volumen", "base", "usuario")
                if any(anterior[k] != meta[k] for k in fijos):
                    raise Error(f"{nodo}: proyecto, servicio, volumen, base y usuario son parte de la identidad")
            else:
                cotejar_docker(bd, nodo, meta)
        comprobar_evidencias(bd, nodo, actual)
        leidos[nodo] = actual
    if not local:
        auditar(bd)
        with bd:
            bd.execute("INSERT INTO instalacion VALUES (1,?,?)", esperado)
    # La fila central es la primera. INSERT con conflicto comprueba el dueño
    # incluso si dos diarios distintos intentan enrolar una instalación nueva.
    for nodo in NODOS:
        actual = pg(nodo, f"""
INSERT INTO transacciones.instalacion(unica,despliegue,directorio)
VALUES (true,'{esperado[0]}','{esperado[1]}') ON CONFLICT DO NOTHING;
SELECT json_build_array(despliegue,directorio) FROM transacciones.instalacion;
""")
        if json.loads(actual) != esperado:
            raise Error(f"{nodo}: el nodo ya tiene otro coordinador")
        meta = dict(top[nodo][0], sistema=leidos[nodo]["sistema"], version=16,
                    registrada=datetime.now(timezone.utc).isoformat())
        with bd:
            bd.execute("""INSERT INTO nodo_administrado VALUES (?,?)
                          ON CONFLICT(nodo) DO UPDATE SET metadatos=excluded.metadatos""",
                       (nodo, json.dumps(meta)))
        print(f"{nodo} inicializado y vinculado")


def metadatos_pitr(bd, nodo):
    registrado = registro(bd, nodo)
    existentes = docker(["ps", "-a", "--format", "{{.Names}}",
                         "--filter", f"name=^/pg-{nodo}$"]).splitlines()
    if f"pg-{nodo}" not in existentes:
        return registrado
    meta, estado = topologia((nodo,))[nodo]
    registrado = cotejar_docker(bd, nodo, meta)
    if estado["Running"] and estado.get("Health", {}).get("Status") == "healthy":
        try:
            pg(nodo, "SELECT 1;")
        except Error:
            pass
        else:
            actual = leer_pg(nodo, meta)
            if actual["sistema"] != registrado["sistema"] or actual["autorizado"] != autorizacion(bd):
                raise Error(f"{nodo}: identidad contradictoria en la instancia activa")
            return registrado
    # Examinar el control cuando todavía existe, en un helper de solo lectura.
    # Un PGDATA ilegible no sustituye al registro anterior como fuente de identidad.
    if not control_original(nodo, registrado):
        print(f"{nodo}: control original ilegible. Se conserva la identidad registrada", file=sys.stderr)
    return registrado


def control_original(nodo, meta):
    try:
        docker(["volume", "inspect", meta["volumen"]])
        control = docker(["run", "--rm", "--network", "none",
                          "--mount", f"type=volume,source={meta['volumen']},target=/ver,readonly",
                          "--entrypoint", "bash", meta["imagen"], "-ceu",
                          "export LC_ALL=C; pg_controldata /ver"])
    except subprocess.CalledProcessError:
        return ""
    sistema = re.search(r"^Database system identifier:\s+([0-9]+)$", control, re.MULTILINE)
    if not sistema or sistema[1] != meta["sistema"]:
        raise Error(f"{nodo}: identidad contradictoria en el volumen original")
    return control
