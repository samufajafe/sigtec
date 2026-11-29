"""Pruebas reales de concurrencia, autoridad del diario y preparación tardía."""
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "transacciones"))
import coordinador_2pc as protocolo
from entorno_sigtec import ENV_DOCKER, ESTADO, Error, RAIZ, laboratorio, pg

CLI = [sys.executable, str(RAIZ / "scripts/transacciones/coordinador_2pc.py")]
CLAVE = b"SIGTEC-auditoria-sintetica"
NODO = "sancarlos"
PASS = 0


def verificar(condicion, descripcion):
    global PASS
    if not condicion:
        raise RuntimeError(f"FAIL {descripcion}")
    PASS += 1
    print(f"PASS {descripcion}", flush=True)


def comando(*args, clave=None, entorno=None, codigo=0, patron=None):
    proc = subprocess.run(CLI + list(args), env={**os.environ, **(entorno or {})},
                          input=clave, capture_output=True, timeout=240)
    salida = (proc.stdout + proc.stderr).decode("utf-8", errors="replace")
    verificar(proc.returncode == codigo and (patron is None or patron in salida),
              f"{' '.join(args[:2])} salida={proc.returncode} {patron or ''}")
    if salida:
        print(salida, end="", flush=True)
    return salida


def nuevo(u, rol="consulta"):
    return ("crear", u, NODO, rol, "Auditoría SIG-TEC")


def esperar(archivo, texto, proceso):
    limite = time.monotonic() + 180
    while time.monotonic() < limite:
        if texto in archivo.read_text(encoding="utf-8", errors="replace"):
            return
        if proceso.poll() is not None:
            raise RuntimeError(archivo.read_text(encoding="utf-8", errors="replace"))
        time.sleep(.2)
    raise RuntimeError(f"Timeout esperando {texto}")


def lanzar(args, ruta, env, clave=None):
    with ruta.open("wb") as salida:
        proc = subprocess.Popen(CLI + list(args), env={**os.environ, **env},
                                stdin=subprocess.PIPE, stdout=salida, stderr=subprocess.STDOUT)
    if clave:
        proc.stdin.write(clave)
    proc.stdin.close()
    return proc


def correlativo(salida):
    return re.search(r"(?m)^Transacción ([a-f0-9]{32})", salida)[1]


def evidencia(n):
    return pg("central", f"SELECT count(*) FROM auth.usuario WHERE username='{n}';") + "|" + \
        pg(NODO, f"SELECT count(*) FROM pg_roles WHERE rolname='{n}';")


def prueba_2pc(evidencia_dir):
    marca = uuid.uuid4().hex[:12]
    mismo = f"aud_mismo_{marca}"
    otro = f"aud_otro_{marca}"
    ruta = evidencia_dir / f"concurrencia-{marca}.log"
    proceso = lanzar(nuevo(mismo), ruta, {"SIGTEC_2PC_FALLO": "pausa-crear"}, CLAVE)
    try:
        esperar(ruta, "Pausa de concurrencia", proceso)
        comando(*nuevo(mismo), clave=CLAVE, codigo=1, patron="coordinador está ocupado")
        comando(*nuevo(otro), clave=CLAVE, codigo=1, patron="coordinador está ocupado")
        verificar(proceso.wait(timeout=100) == 0, "primera creación concurrente confirmada")
    finally:
        if proceso.poll() is None:
            proceso.kill()
            proceso.wait()
    comando(*nuevo(mismo), clave=CLAVE, codigo=1, patron="Usuario duplicado")
    verificar(evidencia(mismo) == "1|1" and evidencia(otro) == "0|0", "un usuario y un rol, sin efectos parciales")

    tardio = f"aud_tardio_{marca}"
    salida = comando(*nuevo(tardio), clave=CLAVE, entorno={"SIGTEC_2PC_FALLO": "antes-segundo"},
                     codigo=75, patron="central PREPARED")
    tx = correlativo(salida)
    gid = f"sigtec:{tx}:{NODO}"
    comando("resolver", tx, patron="ROLLED_BACK")
    verificar(pg(NODO, f"SELECT EXISTS(SELECT FROM transacciones.cancelacion WHERE gid='{gid}');") == "t",
              "ROLLBACK dejó barrera durable antes de iniciar la segunda preparación")
    op = {"usuario": tardio, "nombre": "Auditoría", "campus": NODO, "rol": "consulta"}
    try:
        protocolo.preparar(op, NODO, gid, CLAVE.decode(), None)
    except Error as exc:
        verificar("preparación cancelada por ROLLBACK durable" in str(exc),
                  "el participante tardío recibió el rechazo de la barrera durable")
    else:
        verificar(False, "se aceptó una preparación tardía")
    verificar(protocolo.estado_pg(op, NODO, gid) == [False, False, False, False] and evidencia(tardio) == "0|0",
              "sin GID, comprobante, rol ni usuario tras la preparación tardía")
    comando("estado", tx, patron='"decision": "ROLLBACK"')

    segundo = evidencia_dir / f"diario-nuevo-{marca}"
    comando("inicializar", entorno={"SIGTEC_ESTADO": str(segundo)}, codigo=1, patron="no autorizado")
    ajeno = evidencia_dir / f"diario-ajeno-{marca}"
    ajeno.mkdir()
    with sqlite3.connect(ESTADO / "coordinador.sqlite3") as live, sqlite3.connect(ajeno / "coordinador.sqlite3") as copy:
        live.backup(copy)
        hash_path = hashlib.sha256(os.path.normcase(str(ajeno.resolve())).encode("utf-8")).hexdigest()
        copy.execute("UPDATE instalacion SET despliegue=?,directorio=?", (uuid.uuid4().hex, hash_path))
    comando(*nuevo(otro), clave=CLAVE, entorno={"SIGTEC_ESTADO": str(ajeno)}, codigo=1, patron="no autorizado")

    desconocido = f"auditoria-desconocida-{marca}"
    pg(NODO, f"BEGIN;\nPREPARE TRANSACTION '{desconocido}';")
    try:
        comando(*nuevo(otro), clave=CLAVE, codigo=1, patron="GID sin registro local")
        verificar(pg(NODO, f"SELECT count(*) FROM pg_prepared_xacts WHERE gid='{desconocido}';") == "1",
                  "GID desconocido conservado")
    finally:
        pg(NODO, f"ROLLBACK PREPARED '{desconocido}';")
    pg(NODO, f"INSERT INTO transacciones.comprobante(gid,usuario) VALUES ('{desconocido}','{otro}');")
    try:
        comando(*nuevo(otro), clave=CLAVE, codigo=1, patron="comprobante sin registro")
    finally:
        pg(NODO, f"DELETE FROM transacciones.comprobante WHERE gid='{desconocido}' AND usuario='{otro}';")

    with sqlite3.connect(ESTADO / "coordinador.sqlite3") as bd:
        tx_commit = bd.execute("SELECT id FROM operacion WHERE usuario=? AND decision='COMMIT'", (mismo,)).fetchone()[0]
        try:
            bd.execute("UPDATE operacion SET decision='ROLLBACK' WHERE id=?", (tx_commit,))
        except sqlite3.IntegrityError:
            verificar(True, "SQLite impide cambiar una decisión COMMIT")
        else:
            verificar(False, "SQLite permitió cambiar una decisión COMMIT")
        finally:
            bd.rollback()
    comando("auditar", patron="Sin transacciones pendientes")


def editor(rol):
    return ["docker", "exec", "-i", "pg-sancarlos", "bash", "-c",
            'export PGPASSWORD="$SIGTEC_DEMO_PASSWORD"; exec psql -XqAtw '
            '-h 127.0.0.1 -U "$1" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1', "--", rol]


def cliente(rol, sql):
    return subprocess.run(editor(rol), input=sql.encode("utf-8"), capture_output=True,
                          timeout=20, env=ENV_DOCKER)


def prueba_barrera(evidencia_dir):
    marca = uuid.uuid4().hex[:12]
    orden = (f"BEGIN;\nINSERT INTO capas.puntos_interes(nombre,tipo,geom) "
             f"VALUES ('aud_barrera_{marca}','otro',ST_SetSRID(ST_MakePoint(420000,1150000),5367));\n"
             "ROLLBACK;\n")
    ruta = evidencia_dir / f"editor-{marca}.log"
    with ExitStack() as stack:
        consola = stack.enter_context(ruta.open("wb"))
        sesion = stack.enter_context(subprocess.Popen(editor("editor_sancarlos"), env=ENV_DOCKER,
                                                     stdin=subprocess.PIPE, stdout=consola, stderr=subprocess.STDOUT))
        sesion.stdin.write((orden + "SELECT 'SESION_ORDINARIA_ABIERTA';\n").encode())
        sesion.stdin.flush()
        esperar(ruta, "SESION_ORDINARIA_ABIERTA", sesion)
        verificar(True, "el editor escribe y mantiene su sesión antes de activar mantenimiento")
        operacion = ("resincronizar", "--confirmar", NODO, "--escrituras-detenidas")
        diario = evidencia_dir / f"barrera-{marca}.log"
        proc = lanzar(operacion, diario, {"SIGTEC_ADMIN_FALLO": "pausa-barrera"})
        try:
            esperar(diario, "Inyección: pausa con barrera activa", proc)
            comando(*operacion, codigo=1, patron="coordinador está ocupado")
            comando(*nuevo(f"aud_pausa_{marca}"), clave=CLAVE, codigo=1, patron="coordinador está ocupado")
            if sesion.poll() is None:
                try:
                    sesion.stdin.write(orden.encode())
                    sesion.stdin.flush()
                except BrokenPipeError:
                    pass
            verificar(sesion.wait(timeout=20) != 0, "el editor conectado perdió la sesión")
            prueba = cliente("editor_sancarlos", orden)
            verificar(prueba.returncode and b"pg_hba.conf rejects connection" in prueba.stderr,
                      "rechazo real a un editor nuevo")
            prueba = cliente("consulta_sancarlos", "SELECT 1;\n")
            verificar(prueba.returncode and b"pg_hba.conf rejects connection" in prueba.stderr,
                      "rechazo real a usuario de consulta durante la barrera")
            verificar(pg(NODO, "SELECT 1;") == "1", "el acceso administrativo continúa")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
        comando("recuperacion", "estado", patron="MAINTENANCE_ACTIVE")
        comando(*operacion, codigo=1, patron="Mantenimiento interrumpido")
        comando("resolver", "todos", codigo=1, patron="Mantenimiento interrumpido")
        prueba = cliente("editor_sancarlos", orden)
        verificar(prueba.returncode and b"pg_hba.conf rejects connection" in prueba.stderr,
                  "la caída libera el bloqueo y conserva el rechazo efectivo")
        comando("recuperacion", "cancelar", "--confirmar", NODO, patron="COMPLETED")
        verificar(cliente("editor_sancarlos", orden).returncode == 0, "el editor vuelve a escribir")
        prueba = cliente("consulta_sancarlos", orden)
        verificar(prueba.returncode and b"permission denied" in prueba.stderr,
                  "la cuenta consulta conserva acceso sin escritura")


if __name__ == "__main__":
    try:
        laboratorio()
        modo = sys.argv[1]
        evidencia_dir = RAIZ / ".sigtec/evidencia/auditoria-2"
        {"2pc": prueba_2pc, "barrera": prueba_barrera}[modo](evidencia_dir)
    except (RuntimeError, subprocess.SubprocessError, OSError) as exc:
        print(exc, file=sys.stderr)
        print(f"TOTAL PASS={PASS} FAIL=1")
        sys.exit(1)
    print(f"TOTAL PASS={PASS} FAIL=0")
