"""Exclusión, barrera HBA y diario reanudable de las operaciones administrativas."""
import ctypes
import json
import os
import re
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

import instalacion
from entorno_sigtec import BASH, ESTADO, NODOS, RAIZ, Error, docker, inspeccionar, laboratorio, pg

MARCA = ESTADO / "mantenimiento"
HBA = "/wal_archive/sigtec-mantenimiento.conf"
RETROCESO = {"ORIGINAL_PRESERVED", "TRANSFER_IN_PROGRESS", "TRANSFER_VERIFIED"}
PUNTOS = {"barrera", "pausa-barrera", "original", "transferencia", "arranque"}


def reemplazar(origen, destino):
    for intento in range(20):
        try:
            os.replace(origen, destino)
            return
        except PermissionError:
            # Windows puede negar temporalmente el renombre al escanear un
            # archivo recién abierto. Nunca se borra el destino para reintentar.
            if os.name != "nt" or intento == 19:
                raise
            time.sleep(.15)


def guardar(op, etapa=None):
    if etapa:
        op["etapa"] = etapa
        op["transiciones"].append([datetime.now(timezone.utc).isoformat(), etapa])
    tmp = ESTADO / f".mantenimiento-{uuid.uuid4().hex}"
    with tmp.open("x", encoding="utf-8") as f:
        json.dump(op, f, ensure_ascii=True)
        f.flush()
        os.fsync(f.fileno())
    reemplazar(tmp, MARCA)
    if os.name != "nt":
        fd = os.open(ESTADO, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    if etapa:
        print(f"Mantenimiento {op['id']} {etapa}", flush=True)


def cargar():
    if not MARCA.exists():
        raise Error("Sin mantenimiento pendiente")
    try:
        return json.loads(MARCA.read_text(encoding="utf-8"))
    except ValueError:
        raise Error("Marca de la versión anterior. Reconcilie con el diario antes de administrar") from None


def pid_vivo(pid):
    if os.name == "nt":
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.restype = wintypes.HANDLE
        kernel.CloseHandle.argtypes = (wintypes.HANDLE,)
        kernel.GetExitCodeProcess.argtypes = (wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD))
        handle = kernel.OpenProcess(0x1000, False, pid)
        if not handle:
            # INVALID_PARAMETER indica que el PID ya no existe.
            return ctypes.get_last_error() != 87
        try:
            codigo = wintypes.DWORD()
            return not kernel.GetExitCodeProcess(handle, ctypes.byref(codigo)) or codigo.value == 259
        finally:
            kernel.CloseHandle(handle)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def verificar_inactivo(op):
    pid = op.get("hijo")
    if pid and pid_vivo(pid):
        raise Error(f"Trabajador del mantenimiento aún activo (PID {pid})")
    if docker(["ps", "-q", "--filter", f"label=sigtec.mantenimiento={op['id']}"]):
        raise Error("Un trabajador Docker de la sustitución todavía está activo")


def ejecutar(op, script, *args, fase_fallo=""):
    # El hijo espera autorización antes de lanzar Bash. De este modo un
    # coordinador interrumpido deja su PID ya grabado, o el hijo recibe EOF.
    env = {**os.environ, "SIGTEC_ADMIN_ID": op["id"], "SIGTEC_FALLO_ACTIVO": fase_fallo}
    for k, v in op.get("plan", {}).items():
        env[f"SIGTEC_PLAN_{k.upper()}"] = str(v)
    ruta = (RAIZ / "scripts/respaldos" / script).as_posix()
    worker = (RAIZ / "scripts/transacciones/trabajador_admin.py").as_posix()
    hijo = subprocess.Popen([sys.executable, worker, BASH, ruta, *args], env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        op["hijo"] = hijo.pid
        guardar(op)
        salida, _ = hijo.communicate(b"ejecutar\n", timeout=1800)
    except subprocess.TimeoutExpired:
        raise Error(f"Tiempo agotado para {script}; el trabajador sigue registrado en el diario") from None
    finally:
        hijo.stdin.close()
        hijo.stdout.close()
    op.pop("hijo", None)
    guardar(op)
    texto = salida.decode("utf-8", errors="replace")
    print(texto, end="", flush=True)
    if hijo.returncode:
        raise Error(f"{script} {' '.join(args[:1])}: salida {hijo.returncode}")
    return texto.splitlines()


def reglas(op, meta):
    admin = meta["usuario"]
    return (
        f"# sigtec {op['id']}\n"
        f'local all "{admin}" trust\n'
        "local all replicador trust\n"
        "local replication replicador trust\n"
        "host all replicador 0.0.0.0/0 scram-sha-256\n"
        "host all replicador ::/0 scram-sha-256\n"
        "host replication replicador 0.0.0.0/0 scram-sha-256\n"
        "host replication replicador ::/0 scram-sha-256\n"
        "local all all reject\n"
        "local replication all reject\n"
        "host all,replication all 0.0.0.0/0 reject\n"
        "host all,replication all ::/0 reject\n"
    )


def cambiar_archivo(op, meta, activa):
    codigo = """
set -euo pipefail
f=/archivo/sigtec-mantenimiento.conf
if [[ -e $f ]]; then
  [[ -f $f && ! -L $f && $(head -n 1 "$f") == "# sigtec $1" ]]
fi
if [[ $2 == quitar ]]; then
  if [[ -e $f ]]; then rm -- "$f"; fi
else
  tmp=$(mktemp /archivo/.sigtec-hba-XXXXXXXX)
  trap 'rm -f -- "$tmp"' EXIT
  cat >"$tmp"
  chmod 0644 "$tmp"
  sync -f "$tmp"
  mv -T -- "$tmp" "$f"
fi
sync -f /archivo
"""
    docker(["run", "--rm", "-i", "--network", "none", "--label", f"sigtec.mantenimiento={op['id']}",
            "--mount", f"type=bind,source={meta['wal']},target=/archivo",
            "--entrypoint", "bash", meta["imagen"], "-c", codigo, "--", op["id"],
            "poner" if activa else "quitar"], reglas(op, meta).encode("ascii"), tiempo=90)


def sonda(nodo, activa):
    # Se usan conexiones reales. Un error de contraseña, rol o transporte
    # tiene un resultado diferente del rechazo de la regla cargada.
    codigo = """
set -euo pipefail
export PGCONNECT_TIMEOUT=2 LC_ALL=C PGPASSWORD=''
for host in 127.0.0.1 /var/run/postgresql; do
  hasta=$((SECONDS+12))
  while :; do
    if salida=$(psql -XqAtw -h "$host" -U sigtec_mantenimiento_sonda -d "$POSTGRES_DB" -c 'SELECT 1' 2>&1); then
      exit 1
    fi
    case "$1:$salida" in
      on:*'pg_hba.conf rejects connection'*) break;;
      off:*'no password supplied'*|off:*'role "sigtec_mantenimiento_sonda" does not exist'*) break;;
    esac
    (( SECONDS < hasta )) || exit 1
    sleep 1
  done
done
"""
    try:
        docker(["exec", f"pg-{nodo}", "bash", "-c", codigo, "--", "on" if activa else "off"], tiempo=30)
    except subprocess.SubprocessError:
        raise Error(f"{nodo}: la sonda no comprobó el estado HBA solicitado") from None


def verificar_barrera(nodo):
    if pg(nodo, f"""SELECT
      NOT EXISTS(SELECT FROM pg_hba_file_rules WHERE error IS NOT NULL)
      AND (SELECT count(*) FROM pg_hba_file_rules WHERE file_name='{HBA}')=11
      AND (SELECT min(rule_number) FROM pg_hba_file_rules WHERE file_name='{HBA}')=1;
""") != "t":
        raise Error(f"{nodo}: HBA no incorpora la barrera como primeras reglas")
    sonda(nodo, True)


def barrera(op, activa):
    for nodo in NODOS:
        meta = op["nodos"][nodo]
        # La configuración base permanece intacta y la regla temporal tiene
        # propietario verificable. Nunca se sobrescribe otra operación.
        cambiar_archivo(op, meta, activa)
    arrancar = op.get("arranque_previo") if activa else None
    for nodo in NODOS:
        if nodo == arrancar:
            continue
        if pg(nodo, "SELECT pg_reload_conf();") != "t":
            raise Error(f"{nodo}: no se pudo recargar HBA")
        if activa:
            verificar_barrera(nodo)
        else:
            sonda(nodo, False)
    if arrancar:
        print(f"{arrancar}: arranque de diagnóstico con HBA ya protegido", flush=True)
        if not inspeccionar(f"pg-{arrancar}")[0]["State"]["Running"]:
            docker(["start", f"pg-{arrancar}"], tiempo=120)
        limite = time.monotonic() + 90
        while inspeccionar(f"pg-{arrancar}")[0]["State"].get("Health", {}).get("Status") != "healthy":
            if time.monotonic() >= limite:
                raise Error(f"{arrancar}: arranque no verificable; se conserva el mantenimiento")
            time.sleep(2)
        pg(arrancar, "SELECT pg_reload_conf();")
        verificar_barrera(arrancar)
    if activa:
        condicion = """a.backend_type='client backend' AND a.pid<>pg_backend_pid()
          AND a.usename IS DISTINCT FROM 'replicador'
          AND NOT EXISTS(SELECT FROM pg_roles r WHERE r.rolname=a.usename AND r.rolsuper)"""
        timeout = max(int(pg(n, "SELECT setting FROM pg_settings WHERE name='authentication_timeout';"))
                      for n in NODOS)
        for nodo in NODOS:
            pg(nodo, f"SELECT pg_terminate_backend(a.pid,5000) FROM pg_stat_activity a WHERE {condicion}")
        # Una autenticación que empezó antes de la recarga puede seguir en
        # curso. Dejar transcurrir su límite antes de la comprobación definitiva.
        print(f"Esperando hasta {timeout}s por autenticaciones anteriores a la recarga", flush=True)
        limite = time.monotonic() + timeout
        while time.monotonic() < limite:
            time.sleep(min(5, max(0, limite - time.monotonic())))
        for nodo in NODOS:
            pg(nodo, f"SELECT pg_terminate_backend(a.pid,5000) FROM pg_stat_activity a WHERE {condicion}")
            if pg(nodo, f"SELECT count(*) FROM pg_stat_activity a WHERE {condicion}") != "0":
                raise Error(f"{nodo}: quedan sesiones ordinarias")
    print(f"Barrera de mantenimiento {'activa y sondeada' if activa else 'retirada y sondeada'}", flush=True)


def comprobar_configuracion(original_detenido=None):
    for nodo in NODOS:
        try:
            if nodo == original_detenido:
                cont = inspeccionar(f"pg-{nodo}")[0]
                ruta = next(m["Source"] for m in cont["Mounts"]
                            if m["Destination"] == "/etc/postgresql/pg_hba.conf" and m["Type"] == "bind")
                if "," in ruta or "hba_file=/etc/postgresql/pg_hba.conf" not in cont["Config"]["Cmd"]:
                    raise Error(f"{nodo}: montaje HBA no conforme")
                docker(["run", "--rm", "--network", "none", "--mount",
                        f"type=bind,source={ruta},target=/reglas,readonly",
                        "--entrypoint", "grep", cont["Image"], "-Fx",
                        f"include_if_exists {HBA}", "/reglas"])
                continue
            docker(["exec", f"pg-{nodo}", "grep", "-Fx",
                    f"include_if_exists {HBA}", "/etc/postgresql/pg_hba.conf"])
        except (subprocess.SubprocessError, StopIteration):
            raise Error(f"{nodo}: el bind HBA requiere la configuración actualizada antes de mantenimiento") from None


def candidato(bd, nodo, cont, usr, base, auditar, reconciliar, original_disponible=True):
    if not re.fullmatch(r"sigtec-pitr-[a-f0-9]{16}", cont):
        raise Error("Identidad de la copia aislada inválida")
    meta = instalacion.registro(bd, nodo)
    info = inspeccionar(cont)[0]
    etiquetas = info["Config"]["Labels"]
    if (etiquetas.get("sigtec.operacion") != "pitr" or etiquetas.get("sigtec.nodo") != nodo
            or etiquetas.get("sigtec.usuario") != usr or etiquetas.get("sigtec.base") != base
            or etiquetas.get("sigtec.sistema") != meta["sistema"]
            or info["Image"] != meta["imagen"] or info["HostConfig"]["NetworkMode"] != "none"):
        raise Error("La copia no es una recuperación aislada verificada de este nodo")
    copia = (cont, "55432", usr, base)
    if pg(nodo, "SELECT pg_is_in_recovery();", copia) != "f":
        raise Error("Promueva la copia aislada antes de solicitar la sustitución")
    if pg(nodo, "SELECT gid FROM pg_prepared_xacts;", copia):
        raise Error("La copia contiene transacciones preparadas")
    instalacion.validar_copia(bd, nodo, copia)
    auditar(bd, nodo, copia, original_disponible)
    reconciliar(nodo, copia, original_disponible)
    return info


def fallo(punto, armado):
    if armado == "pausa-barrera" and punto == "barrera":
        print("Inyección: pausa con barrera activa", flush=True)
        time.sleep(35)
        os._exit(75)
    if punto == armado:
        print(f"Inyección: interrupción en {punto}", flush=True)
        os._exit(75)


def inyeccion():
    armado = os.environ.get("SIGTEC_ADMIN_FALLO", "")
    if armado:
        laboratorio()
        if armado not in PUNTOS:
            raise Error("Punto de fallo de mantenimiento desconocido")
    return armado


def inicio(bd, args, auditar, reconciliar):
    n = args.confirmar
    if n not in NODOS or not args.escrituras_detenidas:
        raise Error("Confirme el nodo y la ventana de mantenimiento")
    armado = inyeccion()
    sustitucion = args.accion == "mantenimiento"
    top = instalacion.validar(bd, omitidos=(n,) if sustitucion else ())
    estado = top[n][1]
    disponible = estado["Running"] and estado.get("Health", {}).get("Status") == "healthy"
    if not sustitucion and not disponible:
        raise Error(f"{n}: para resincronizar manualmente deben responder los seis nodos")
    id_op = uuid.uuid4().hex[:16]
    op = {"id": id_op, "nodo": n, "nodos": {x: instalacion.registro(bd, x) for x in NODOS},
          "despliegue": instalacion.autorizacion(bd)[0], "transiciones": [],
          "tipo": "resincronizar", "barrera": "pendiente"}
    if sustitucion:
        nodo, cont, usr, base, diario = args.datos
        if nodo != n:
            raise Error("La confirmación debe indicar el nodo de origen")
        if disponible:
            instalacion.validar(bd)
        copia = candidato(bd, n, cont, usr, base, auditar, reconciliar, disponible)
        vol = next((m["Name"] for m in copia["Mounts"]
                    if m["Type"] == "volume" and m["Destination"] == "/var/lib/postgresql/data"), "")
        if vol != f"{cont}-datos" or vol == op["nodos"][n]["volumen"]:
            raise Error("Volumen aislado inesperado")
        op.update(tipo="sustituir", cont=cont, usuario=usr, base=base, aislado=vol, diario=diario,
                  operativo=op["nodos"][n]["volumen"], original=f"sigtec-original-{id_op}-datos",
                  sistema=op["nodos"][n]["sistema"], resultado="pitr")
        if not disponible:
            # Las réplicas no demuestran IDs que se reservaron o eliminaron.
            # Verificar el original solo si el control indica apagado limpio.
            if n != "central":
                consulta = f"""SELECT coalesce(max(((xpath('/row/m/text()', query_to_xml(
                  format('SELECT coalesce(max(id),0) AS m FROM %I.%I', '{n}', capa_codigo),
                  false, true, '')))[1]::text)::bigint),0) FROM sig.capa;"""
                cotas = [int(pg(x, consulta)) for x in NODOS if x != n]
                print(f"{n}: máximo observable en réplicas {max(cotas)} (cota inferior)", flush=True)
            control = instalacion.control_original(n, op["nodos"][n])
            if estado["Running"] or not re.search(r"^Database cluster state:\s+shut down$", control, re.MULTILINE):
                raise Error(f"{n}: falta evidencia verificable de los máximos y credenciales del original. "
                            "El diario y la copia se conservaron; se requiere conciliación administrativa")
            op["arranque_previo"] = n
    else:
        auditar(bd)
    comprobar_configuracion(op.get("arranque_previo"))
    guardar(op, "PRECHECK")
    avanzar(bd, op, auditar, reconciliar, armado)


def validar_fase(op, *partes):
    return ejecutar(op, "sustituir_validado.sh", *partes, op["nodo"], op["cont"],
                    op["operativo"], op["aislado"], op["original"], op["sistema"])


def avanzar(bd, op, auditar, reconciliar, armado=""):
    n = op["nodo"]
    etapa = op["etapa"]
    if etapa == "PRECHECK":
        barrera(op, True)
        instalacion.validar(bd)
        op["barrera"] = "activa"
        guardar(op, "MAINTENANCE_ACTIVE")
        fallo("barrera", armado)
    if op["tipo"] == "sustituir":
        avanzar_sustitucion(bd, op, auditar, reconciliar, armado)
    elif op["etapa"] in ("MAINTENANCE_ACTIVE", "BACKING_UP", "REBUILDING"):
        if op["etapa"] != "REBUILDING":
            guardar(op, "BACKING_UP")
            ejecutar(op, "respaldo_logico.sh", "todos")
        guardar(op, "REBUILDING")
        ejecutar(op, "sustituir_validado.sh", "replicas", n)
        guardar(op, "REPLICATION_REBUILT")
    if op["etapa"] == "REPLICATION_REBUILT":
        instalacion.validar(bd)
        auditar(bd)
        guardar(op, "VALIDATION_COMPLETE")
    if op["etapa"] in ("VALIDATION_COMPLETE", "RELEASING", "CANCEL_VERIFIED"):
        guardar(op, "RELEASING")
        barrera(op, False)
        op["barrera"] = "retirada"
        guardar(op, "COMPLETED")
    if op["etapa"] == "COMPLETED":
        archivo = ESTADO / f"mantenimiento-{op['id']}.json"
        reemplazar(MARCA, archivo)
    else:
        raise Error(f"Etapa pendiente de conciliación: {op['etapa']}")


def avanzar_sustitucion(bd, op, auditar, reconciliar, armado):
    n = op["nodo"]
    if op["etapa"] in ("MAINTENANCE_ACTIVE", "PREPARING"):
        candidato(bd, n, op["cont"], op["usuario"], op["base"], auditar, reconciliar)
        guardar(op, "PREPARING")
        lineas = validar_fase(op, "preparar")
        plan = [l.split()[1:] for l in lineas if l.startswith("SIGTEC_PLAN ")]
        refs = [l.removeprefix("SIGTEC_REF ") for l in lineas if l.startswith("SIGTEC_REF ")]
        if len(plan) != 1 or len(plan[0]) != 5 or len(refs) != 40:
            raise Error("Plan de sustitución incompleto")
        op["plan"] = dict(zip(("piso", "usuarios", "estilos", "anterior", "nueva"), plan[0]),
                          referencias="\n".join(refs),
                          refs_original="\n".join(l.removeprefix("SIGTEC_ORIG ")
                                                   for l in lineas if l.startswith("SIGTEC_ORIG ")))
        guardar(op, "REPLICATION_PAUSED")
    if op["etapa"] in ("REPLICATION_PAUSED", "STOPPING"):
        guardar(op, "STOPPING")
        validar_fase(op, "parar")
        guardar(op, "SOURCE_STOPPED")
    if op["etapa"] in ("SOURCE_STOPPED", "COPYING_ORIGINAL"):
        guardar(op, "COPYING_ORIGINAL")
        lineas = validar_fase(op, "preservar")
        sumas = {k: v for _, k, v in (l.split() for l in lineas if l.startswith("SIGTEC_SHA "))}
        if set(sumas) != {"original", "aislado"} or not all(
                re.fullmatch(r"[a-f0-9]{64}", s) for s in sumas.values()):
            raise Error("Faltan comprobantes de integridad de los volúmenes")
        op["plan"].update(sha_original=sumas["original"], sha_aislado=sumas["aislado"])
        guardar(op, "ORIGINAL_PRESERVED")
        fallo("original", armado)
    if op["etapa"] in ("ORIGINAL_PRESERVED", "TRANSFER_IN_PROGRESS"):
        guardar(op, "TRANSFER_IN_PROGRESS")
        ejecutar(op, "sustituir_validado.sh", "transferir", n, op["cont"], op["operativo"],
                 op["aislado"], op["original"], op["sistema"], op["resultado"],
                 fase_fallo=armado if armado == "transferencia" else "")
        guardar(op, "TRANSFER_VERIFIED")
    if op["etapa"] in ("TRANSFER_VERIFIED", "STARTING"):
        guardar(op, "STARTING")
        validar_fase(op, "arrancar")
        verificar_barrera(n)
        guardar(op, "NODE_STARTED")
        fallo("arranque", armado)
    if op["etapa"] in ("NODE_STARTED", "REBUILDING"):
        guardar(op, "REBUILDING")
        validar_fase(op, "validar-original" if op["resultado"] == "original" else "reconstruir")
        guardar(op, "REPLICATION_REBUILT")


def recuperar(bd, args, auditar, reconciliar):
    op = cargar()
    if op["despliegue"] != instalacion.autorizacion(bd)[0]:
        raise Error("El mantenimiento pertenece a otro despliegue")
    if args.modo == "estado":
        resumen = {k: v for k, v in op.items() if k not in ("nodos", "plan")}
        resumen["recuperacion_requerida"] = op["etapa"] != "COMPLETED"
        if op.get("plan"):
            resumen["timelines"] = {k: op["plan"][k] for k in ("anterior", "nueva")}
            resumen["sumas_volumenes"] = {k: v for k, v in op["plan"].items() if k.startswith("sha_")}
        resumen["acciones"] = ["reanudar"]
        if op["etapa"] in RETROCESO:
            resumen["acciones"].append("original")
        if op["etapa"] in ("PRECHECK", "MAINTENANCE_ACTIVE"):
            resumen["acciones"].append("cancelar")
        print(json.dumps(resumen, ensure_ascii=True, indent=2))
        return
    if args.confirmar != op["nodo"]:
        raise Error("La recuperación exige --confirmar con el nodo de la operación")
    verificar_inactivo(op)
    etapa = op["etapa"]
    omitir = (op["nodo"],) if ((op.get("arranque_previo") and etapa == "PRECHECK") or (
        op["tipo"] == "sustituir" and etapa not in (
        "PRECHECK", "MAINTENANCE_ACTIVE", "PREPARING", "REPLICATION_PAUSED",
        "REPLICATION_REBUILT", "VALIDATION_COMPLETE", "RELEASING", "COMPLETED"))) else ()
    instalacion.validar(bd, omitidos=omitir)
    if op["barrera"] == "activa" and etapa not in ("RELEASING", "COMPLETED"):
        for nodo in NODOS:
            if nodo not in omitir:
                verificar_barrera(nodo)
    if args.modo == "original":
        if etapa not in RETROCESO:
            raise Error("La recuperación física del original está cerrada desde el intento de arranque")
        op["resultado"] = "original"
        guardar(op, "TRANSFER_IN_PROGRESS")
    elif args.modo == "cancelar":
        if etapa not in ("PRECHECK", "MAINTENANCE_ACTIVE", "CANCEL_VERIFIED"):
            raise Error("Ya hubo acción sobre la topología. Reanude la operación")
        auditar(bd)
        ejecutar(op, "resincronizar_nodo.sh", "--verificar")
        guardar(op, "CANCEL_VERIFIED")
    avanzar(bd, op, auditar, reconciliar, inyeccion())
