#!/usr/bin/env python3
"""Coordinador 2PC de auth.usuario y el rol de acceso del campus."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import uuid

RAIZ = Path(__file__).resolve().parents[2]
ESTADO = RAIZ / ".sigtec"
CAMPUS = ("cartago", "sanjose", "sancarlos", "alajuela", "limon")
NODOS = ("central", *CAMPUS)
GRUPOS = {"editor": "sigtec_editor", "consulta": "sigtec_lectura"}
FINAL = ("COMMITTED", "ROLLED_BACK")
OCULTAR_SQL = """
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_error_verbosity = 'terse';
SET log_duration = off;
SET log_min_duration_statement = -1;
SET log_min_duration_sample = -1;
SET log_transaction_sample_rate = 0;
SET track_activities = off;
"""


class Error(RuntimeError):
    pass


@contextlib.contextmanager
def bloquear():
    ESTADO.mkdir(mode=0o700, exist_ok=True)
    with (ESTADO / "coordinador.lock").open("a+b") as archivo:
        archivo.seek(0)
        if os.name == "nt":
            import msvcrt
            try:
                msvcrt.locking(archivo.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError:
                raise Error("El coordinador está ocupado") from None
        else:
            import fcntl
            try:
                fcntl.flock(archivo, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Error("El coordinador está ocupado") from None
        # El SO libera el bloqueo al cerrar el descriptor, incluso tras una caída.
        yield


def conectar():
    bd = sqlite3.connect(ESTADO / "coordinador.sqlite3")
    bd.row_factory = sqlite3.Row
    bd.executescript("""
        PRAGMA journal_mode=DELETE;
        PRAGMA synchronous=FULL;
        PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS operacion (
            id TEXT PRIMARY KEY,
            usuario TEXT NOT NULL,
            campus TEXT NOT NULL,
            rol TEXT NOT NULL,
            creada TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
            decision TEXT CHECK(decision IN ('COMMIT','ROLLBACK')),
            estado TEXT NOT NULL,
            detalle TEXT
        );
        CREATE TABLE IF NOT EXISTS participante (
            id TEXT NOT NULL REFERENCES operacion(id),
            nodo TEXT NOT NULL,
            gid TEXT NOT NULL UNIQUE,
            estado TEXT NOT NULL,
            PRIMARY KEY(id,nodo)
        );
        CREATE TRIGGER IF NOT EXISTS decision_inmutable
        BEFORE UPDATE OF decision ON operacion
        WHEN OLD.decision IS NOT NULL AND NEW.decision IS NOT OLD.decision
        BEGIN SELECT RAISE(ABORT, 'decisión inmutable'); END;
    """)
    return bd


def docker(args, entrada=None, tiempo=20):
    return subprocess.run(
        ["docker", *args], input=entrada, capture_output=True,
        timeout=tiempo, check=True,
        env={**os.environ, "MSYS_NO_PATHCONV": "1", "MSYS2_ARG_CONV_EXCL": "*"},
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
        # Una excepción de psql puede contener el SQL con datos confidenciales.
        raise Error(f"{nodo}: Docker/psql rechazó la operación (salida {exc.returncode})") from None


def literal(valor):
    # Texto UTF-8 por stdin, incluidos comillas, saltos de línea y barras.
    return f"convert_from(decode('{valor.encode('utf-8').hex()}','hex'),'UTF8')"


def bloquear_gid(gid):
    # GID interno generado con UUID y nombre fijo del nodo.
    return f"SELECT pg_advisory_lock(hashtextextended('{gid}', 0));\n"


def consulta_estado(op, nodo, gid):
    u = literal(op["usuario"])
    if nodo == "central":
        existe = f"SELECT FROM auth.usuario WHERE username = {u}"
        esperado = (f"{existe} AND rol = '{op['rol']}' AND campus_id = "
                    f"(SELECT campus_id FROM sig.campus WHERE codigo = '{op['campus']}')")
    else:
        existe = f"SELECT FROM pg_roles WHERE rolname = {u}"
        esperado = (
            f"{existe} AND rolcanlogin AND EXISTS (SELECT FROM pg_auth_members m "
            f"JOIN pg_roles g ON g.oid=m.roleid WHERE m.member=pg_roles.oid "
            f"AND g.rolname='{GRUPOS[op['rol']]}')"
        )
    return (
        "SELECT json_build_array("
        f"EXISTS (SELECT FROM pg_prepared_xacts WHERE gid='{gid}' AND database=current_database()),"
        f"EXISTS (SELECT FROM transacciones.comprobante WHERE gid='{gid}' AND usuario={u}),"
        f"EXISTS ({existe}), EXISTS ({esperado}));"
    )


def estado_pg(op, nodo, gid, copia=None):
    return json.loads(pg(nodo, consulta_estado(op, nodo, gid), copia))


def preparar(op, nodo, gid, clave, fallo):
    u, c = literal(op["usuario"]), literal(clave)
    if nodo == "central":
        operacion = (
            f"SELECT auth.fn_crear_usuario({u}, {c}, {literal(op['nombre'])},"
            f" '{op['campus']}', '{op['rol']}');"
        )
    else:
        operacion = (
            f"SELECT format('CREATE ROLE %I LOGIN PASSWORD %L IN ROLE %I',"
            f" {u}, {c}, '{GRUPOS[op['rol']]}') \\gexec"
        )
    if nodo != "central" and fallo == "fallo-segundo":
        operacion = "SELECT 1/0;"
    pg(nodo, OCULTAR_SQL + "SET synchronous_commit = on;\n" + bloquear_gid(gid) + f"""
BEGIN;
DO $$ BEGIN
    IF current_setting('fsync') <> 'on' OR current_setting('max_prepared_transactions')::int = 0 THEN
        RAISE EXCEPTION 'El participante no admite preparación durable';
    END IF;
    IF EXISTS (SELECT FROM transacciones.cancelacion WHERE gid='{gid}') THEN
        RAISE EXCEPTION 'Preparación cancelada';
    END IF;
END $$;
{operacion}
INSERT INTO transacciones.comprobante(gid,usuario) VALUES ('{gid}',{u});
PREPARE TRANSACTION '{gid}';
""")
    listo, recibo, existe, _ = estado_pg(op, nodo, gid)
    if not listo or recibo or existe:
        raise Error(f"{nodo}: no se comprobó la preparación")


def participantes(bd, tx):
    return bd.execute(
        "SELECT * FROM participante WHERE id=? ORDER BY (nodo!='central')", (tx,)
    ).fetchall()


def cambiar(bd, tx, estado, detalle=None):
    with bd:
        bd.execute("UPDATE operacion SET estado=?,detalle=? WHERE id=?", (estado, detalle, tx))


def marcar(bd, tx, nodo, estado):
    with bd:
        bd.execute("UPDATE participante SET estado=? WHERE id=? AND nodo=?", (estado, tx, nodo))


def decidir(bd, tx, decision):
    with bd:
        bd.execute("UPDATE operacion SET decision=?,estado=? WHERE id=?",
                   (decision, f"{decision}_DECIDED", tx))


def resolver_participante(op, nodo, gid, decision, perder_respuesta=False):
    # El cerrojo serializa con el servidor que pudo sobrevivir al docker exec.
    # La barrera también cubre una sesión de preparación que todavía no arrancó.
    barrera = ""
    if decision == "ROLLBACK":
        barrera = f"INSERT INTO transacciones.cancelacion(gid) VALUES ('{gid}') ON CONFLICT DO NOTHING;\n"
    orden = "SET synchronous_commit = on;\n" + bloquear_gid(gid) + barrera + f"""
SELECT EXISTS (SELECT FROM pg_prepared_xacts WHERE gid='{gid}' AND database=current_database()) AS preparado,
       EXISTS (SELECT FROM transacciones.comprobante WHERE gid='{gid}') AS confirmado \\gset
\\if :preparado
  \\if :confirmado
    SELECT 1/0;
  \\endif
  {decision} PREPARED '{gid}';
\\endif
""" + consulta_estado(op, nodo, gid)
    respuesta = pg(nodo, orden)
    if perder_respuesta:
        os._exit(75)
    preparado, recibo, existe, coincide = json.loads(respuesta)
    if decision == "COMMIT" and not preparado and recibo and coincide:
        return "COMMITTED"
    if decision == "ROLLBACK" and not preparado and not recibo and not existe:
        return "ROLLED_BACK"
    raise Error(f"{nodo}: comprobante o efecto incompatible con {decision}")


def resolver(bd, tx, fallo=None):
    op = bd.execute("SELECT * FROM operacion WHERE id=?", (tx,)).fetchone()
    if op is None:
        raise Error(f"Transacción desconocida: {tx}")
    if op["estado"] in FINAL:
        return op["estado"]
    decision = op["decision"]
    if decision is None:
        decision = "ROLLBACK"
        decidir(bd, tx, decision)
    cambiar(bd, tx, "COMMITTING" if decision == "COMMIT" else "ROLLING_BACK")
    pendientes = []
    for p in participantes(bd, tx):
        nodo = p["nodo"]
        try:
            perder = nodo == "central" and decision == "COMMIT" and fallo == "perder-respuesta"
            nuevo = resolver_participante(op, nodo, p["gid"], decision, perder)
            marcar(bd, tx, nodo, nuevo)
            if nodo == "central" and decision == "COMMIT" and fallo == "tras-primer-commit":
                os._exit(75)
        except Error as exc:
            marcar(bd, tx, nodo, "IN_DOUBT")
            pendientes.append(str(exc))
    if pendientes:
        cambiar(bd, tx, "IN_DOUBT", "; ".join(pendientes))
        raise Error(f"{tx} {decision} pendiente: {'; '.join(pendientes)}")
    estado = "COMMITTED" if decision == "COMMIT" else "ROLLED_BACK"
    cambiar(bd, tx, estado, op["detalle"])
    print(f"{tx} {estado}", flush=True)
    return estado


def crear(bd, args):
    usuario = args.usuario.lower()
    campus = args.campus.lower()
    if not re.fullmatch(r"[a-z][a-z0-9_]{2,40}", usuario):
        raise Error("Usuario inválido: use de 3 a 41 caracteres ASCII, con letra inicial")
    if campus not in CAMPUS or args.rol not in GRUPOS:
        raise Error("Campus o rol inválido")
    if not args.nombre.strip() or "\0" in args.nombre:
        raise Error("Nombre inválido")
    datos = sys.stdin.buffer.read(74)
    if args.sin_salto and datos.endswith(b"\n"):
        datos = datos.removesuffix(b"\n").removesuffix(b"\r")
    if not 1 <= len(datos) <= 72 or b"\0" in datos:
        raise Error("La clave debe tener de 1 a 72 bytes UTF-8 (límite de bcrypt)")
    clave = datos.decode("utf-8")
    fallo = os.environ.get("SIGTEC_2PC_FALLO")
    if fallo:
        laboratorio()
        if fallo not in {"fallo-segundo", "antes-decision", "tras-decision",
                         "tras-primer-commit", "perder-respuesta"}:
            raise Error("Punto de fallo desconocido")
    tx = uuid.uuid4().hex
    op = {"usuario": usuario, "campus": campus, "rol": args.rol, "nombre": args.nombre}
    # Una operación pendiente con el mismo usuario debe resolverse primero.
    if bd.execute("SELECT 1 FROM operacion WHERE usuario=? AND estado NOT IN (?,?)",
                  (usuario, *FINAL)).fetchone():
        raise Error(f"Ya existe una operación pendiente para {usuario}")
    u = literal(usuario)
    if pg("central", f"SELECT EXISTS (SELECT FROM auth.usuario WHERE username={u});") == "t":
        raise Error(f"Usuario duplicado: {usuario}")
    # Prevalidación de duplicado cuando el campus responde. Si no está
    # disponible, la segunda preparación falla y se conserva el ROLLBACK.
    try:
        duplicado = pg(campus, f"SELECT EXISTS (SELECT FROM pg_roles WHERE rolname={u});")
    except Error:
        duplicado = None
    if duplicado == "t":
        raise Error(f"Rol duplicado en {campus}: {usuario}")
    filas = [(tx, nodo, f"sigtec:{tx}:{nodo}", "STARTED") for nodo in ("central", campus)]
    with bd:
        bd.execute("INSERT INTO operacion(id,usuario,campus,rol,estado) VALUES (?,?,?,?,'STARTED')",
                   (tx, usuario, campus, args.rol))
        bd.executemany("INSERT INTO participante(id,nodo,gid,estado) VALUES (?,?,?,?)", filas)
    print(f"Transacción {tx}", flush=True)
    cambiar(bd, tx, "PREPARING")
    try:
        for _, nodo, gid, _ in filas:
            marcar(bd, tx, nodo, "PREPARING")
            preparar(op, nodo, gid, clave, fallo)
            marcar(bd, tx, nodo, "PREPARED")
            print(f"{nodo} PREPARED", flush=True)
    except Error as exc:
        decidir(bd, tx, "ROLLBACK")
        cambiar(bd, tx, "ROLLBACK_DECIDED", str(exc))
        resolver(bd, tx)
        raise Error(f"{tx} revertida: {exc}") from None
    cambiar(bd, tx, "PREPARED")
    if fallo == "antes-decision":
        os._exit(75)
    decidir(bd, tx, "COMMIT")
    if fallo == "tras-decision":
        os._exit(75)
    resolver(bd, tx, fallo)


def laboratorio():
    for nodo in NODOS:
        etiqueta = docker(["inspect", "-f", '{{index .Config.Labels "com.docker.compose.project"}}', f"pg-{nodo}"])
        if etiqueta != "sigtec-respaldos-lab":
            raise Error("La inyección de fallos solo está disponible en sigtec-respaldos-lab")


def desconocidas(bd, exigir_vacio=False):
    conocidas = {(r["nodo"], r["gid"]) for r in bd.execute("SELECT nodo,gid FROM participante")}
    problemas = []
    for nodo in NODOS:
        try:
            gids = pg(nodo, "SELECT gid FROM pg_prepared_xacts ORDER BY gid;")
        except Error as exc:
            problemas.append(str(exc))
            continue
        for gid in gids.splitlines():
            if (nodo, gid) not in conocidas:
                problemas.append(f"{nodo}: GID sin registro local: {gid}")
            elif exigir_vacio:
                problemas.append(f"{nodo}: GID aún preparado: {gid}")
    return problemas


def listar(bd, solo_pendientes=False):
    for op in bd.execute("SELECT * FROM operacion ORDER BY creada,id"):
        if solo_pendientes and op["estado"] in FINAL:
            continue
        registro = dict(op)
        registro["participantes"] = [dict(p) for p in participantes(bd, op["id"])]
        print(json.dumps(registro, ensure_ascii=True))


def inspeccionar(bd, tx):
    op = bd.execute("SELECT * FROM operacion WHERE id=?", (tx,)).fetchone()
    if not op:
        raise Error("Transacción desconocida")
    print(json.dumps(dict(op), ensure_ascii=True))
    problemas = []
    for p in participantes(bd, tx):
        nodo, gid = p["nodo"], p["gid"]
        try:
            preparado, recibo, efecto, coincide = estado_pg(op, nodo, gid)
            print(json.dumps({"nodo": nodo, "gid": gid, "preparado": preparado,
                              "comprobante": recibo, "efecto": efecto, "coincide": coincide}))
        except Error as exc:
            problemas.append(str(exc))
    if problemas:
        raise Error("; ".join(problemas))


def auditar(bd, nodo_recuperado=None, copia=None):
    problemas = desconocidas(bd, exigir_vacio=True)
    conocidos = {(r["nodo"], r["gid"]) for r in bd.execute("SELECT nodo,gid FROM participante")}
    for nodo in NODOS:
        destinos = (None, copia) if nodo == nodo_recuperado else (None,)
        for destino in destinos:
            try:
                recibos = pg(nodo, "SELECT gid FROM transacciones.comprobante ORDER BY gid;", destino)
                for gid in recibos.splitlines():
                    if (nodo, gid) not in conocidos:
                        problemas.append(f"{nodo}: comprobante sin registro de coordinación: {gid}")
            except Error as exc:
                problemas.append(str(exc))
    for op in bd.execute("SELECT * FROM operacion"):
        if op["estado"] not in FINAL:
            problemas.append(f"Operación pendiente: {op['id']}")
            continue
        for p in participantes(bd, op["id"]):
            nodo, gid = p["nodo"], p["gid"]
            destinos = (None, copia) if nodo == nodo_recuperado else (None,)
            for destino in destinos:
                try:
                    preparado, recibo, _, coincide = estado_pg(op, nodo, gid, destino)
                    if preparado or recibo != (op["decision"] == "COMMIT") or (recibo and not coincide):
                        problemas.append(f"{nodo} {('copia' if destino else 'activo')}: {gid} contradice {op['decision']}")
                except Error as exc:
                    problemas.append(f"{gid}: {exc}")
    if problemas:
        raise Error("\n".join(problemas))


def reconciliar(nodo_recuperado, copia):
    # Compara también usuarios de antes de incorporar 2PC. Los hashes se
    # comparan en memoria sin escribirlos en el diario ni en las evidencias.
    campos = "username,password_hash,nombre_completo,correo,campus_id,rol,activo"
    central = f"SELECT to_json(r) FROM (SELECT {campos} FROM auth.usuario ORDER BY username) r;"
    roles = """
SELECT to_json(r) FROM (
    SELECT u.rolname, u.rolpassword, u.rolcanlogin, g.rolname AS grupo
    FROM pg_auth_members m JOIN pg_authid u ON u.oid=m.member
    JOIN pg_roles g ON g.oid=m.roleid
    WHERE g.rolname IN ('sigtec_lectura','sigtec_editor') AND u.rolcanlogin
    ORDER BY u.rolname,g.rolname
) r;"""
    for nodo in NODOS:
        consulta = central if nodo == "central" else roles
        activo = pg(nodo, consulta)
        if nodo == nodo_recuperado and activo != pg(nodo, consulta, copia):
            antes = [json.loads(x) for x in activo.splitlines()]
            despues = [json.loads(x) for x in pg(nodo, consulta, copia).splitlines()]
            campo = "username" if nodo == "central" else "rolname"
            a = {r[campo]: r for r in antes}
            b = {r[campo]: r for r in despues}
            cambios = sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))
            raise Error(f"{nodo}: usuarios/grupos distintos en PITR: {', '.join(cambios)}")
    esperado = {n: set() for n in CAMPUS}
    usuarios = pg("central", "SELECT u.username || '|' || c.codigo || '|' || u.rol "
                             "FROM auth.usuario u JOIN sig.campus c USING (campus_id);")
    for fila in usuarios.splitlines():
        usuario, campus, rol = fila.split("|")
        esperado[campus].add((usuario, GRUPOS[rol]))
    for nodo in CAMPUS:
        actuales = {(r["rolname"], r["grupo"]) for r in map(json.loads, pg(nodo, roles).splitlines())}
        diferencia = esperado[nodo] ^ actuales
        if diferencia:
            raise Error(f"{nodo}: usuarios centrales y roles difieren: {sorted(diferencia)}")


def mantenimiento(bd, args):
    nodo, cont, usr, base, diario = args.datos
    if not re.fullmatch(r"sigtec-pitr-[a-f0-9]{16}", cont) or nodo not in NODOS:
        raise Error("Identidad de la copia aislada inválida")
    if args.confirmar != nodo or not args.escrituras_detenidas:
        raise Error("Confirme el nodo y detenga las escrituras")
    etiquetas = json.loads(docker(["inspect", "-f", "{{json .Config.Labels}}", cont]))
    if (etiquetas.get("sigtec.operacion") != "pitr" or etiquetas.get("sigtec.nodo") != nodo
            or etiquetas.get("sigtec.usuario") != usr or etiquetas.get("sigtec.base") != base
            or docker(["inspect", "-f", "{{.HostConfig.NetworkMode}}", cont]) != "none"):
        raise Error("La copia no es una recuperación aislada de este nodo")
    copia = (cont, "55432", usr, base)
    if pg(nodo, "SELECT pg_is_in_recovery();", copia) != "f":
        raise Error("La copia todavía está en recuperación")
    if pg(nodo, "SELECT gid FROM pg_prepared_xacts;", copia):
        raise Error("La copia contiene transacciones preparadas")
    auditar(bd, nodo, copia)
    reconciliar(nodo, copia)
    # La barrera sobrevive a fallos posteriores al comienzo de la sustitución.
    marca = ESTADO / "mantenimiento"
    with marca.open("x", encoding="utf-8") as salida:
        salida.write(f"{nodo} {cont} {diario}\n")
        salida.flush()
        os.fsync(salida.fileno())
    resultado = subprocess.run(
        [os.environ.get("SIGTEC_BASH_EXE", "bash"),
         (RAIZ / "scripts/respaldos/sustituir_validado.sh").as_posix(), nodo, cont],
        check=False,
    ).returncode
    if resultado:
        raise Error(f"Sustitución interrumpida. Revisar {diario} y conservar {marca}")
    marca.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="accion", required=True)
    for modo in ("inicializar", "listar", "pendientes", "desconocidas", "auditar"):
        sub.add_parser(modo)
    sub.add_parser("estado").add_argument("id")
    sub.add_parser("resolver").add_argument("id", help="UUID o todos")
    m = sub.add_parser("mantenimiento")
    m.add_argument("datos", nargs=5)
    m.add_argument("--confirmar", required=True)
    m.add_argument("--escrituras-detenidas", action="store_true")
    c = sub.add_parser("crear")
    c.add_argument("usuario")
    c.add_argument("campus")
    c.add_argument("rol")
    c.add_argument("nombre")
    c.add_argument("--sin-salto", action="store_true", help="Quitar el Enter terminal de la clave")
    args = parser.parse_args()
    try:
        with bloquear(), contextlib.closing(conectar()) as bd:
            if args.accion in ("crear", "inicializar", "resolver", "mantenimiento") and (ESTADO / "mantenimiento").exists():
                raise Error("Mantenimiento interrumpido: revise .sigtec/mantenimiento y su diario")
            if args.accion == "crear":
                crear(bd, args)
            elif args.accion == "inicializar":
                orden = (RAIZ / "sql/transacciones/01_comprobantes.sql").read_text(encoding="utf-8")
                for nodo in NODOS:
                    pg(nodo, orden)
                    print(f"{nodo} inicializado")
            elif args.accion in ("listar", "pendientes"):
                listar(bd, args.accion == "pendientes")
            elif args.accion == "estado":
                inspeccionar(bd, args.id)
            elif args.accion == "desconocidas":
                problemas = desconocidas(bd)
                if problemas:
                    raise Error("\n".join(problemas))
                print("Sin transacciones preparadas desconocidas")
            elif args.accion == "auditar":
                auditar(bd)
                print("Sin transacciones pendientes ni contradicciones")
            elif args.accion == "mantenimiento":
                mantenimiento(bd, args)
            elif args.id != "todos":
                if resolver(bd, args.id) not in FINAL:
                    return 1
            else:
                errores = []
                for fila in bd.execute("SELECT id FROM operacion WHERE estado NOT IN (?,?)", FINAL).fetchall():
                    try:
                        resolver(bd, fila["id"])
                    except Error as exc:
                        errores.append(str(exc))
                errores.extend(desconocidas(bd))
                if errores:
                    raise Error("\n".join(errores))
    except (Error, OSError, sqlite3.Error, UnicodeError, subprocess.SubprocessError) as exc:
        if isinstance(exc, (subprocess.SubprocessError, UnicodeError)):
            print("ERROR: no se pudo ejecutar el proceso o decodificar la entrada", file=sys.stderr)
        else:
            print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    sys.exit(main())
