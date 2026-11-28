# SIG-TEC — Transacciones distribuidas, respaldos y recuperación

*Módulo de Justin · Transacciones, respaldos y recuperación (20 %)*

## 1. Alcance y arquitectura

Los scripts operan sobre los seis nodos PostgreSQL 16 + PostGIS 3.4 del Compose. Los campus conservan la propiedad de sus esquemas. El central autentica, consolida las réplicas y publica los estilos institucionales.

| Componente | Estado durable | Operación |
|---|---|---|
| Respaldo lógico | `backups/<nodo>/logicos/<id>/` | Dump personalizado, objetos globales, manifiesto y SHA-256 |
| Respaldo físico | `backups/<nodo>/fisicos/<id>/` | Clúster plano, WAL transmitido, manifiesto PostgreSQL verificado |
| Archivado | `wal_archive/<nodo>/<system_identifier>/` | Segmentos y archivos de historial por clúster |
| PITR | Volumen Docker independiente y diario en `.sigtec/evidencia/` | Recuperación en pausa, promoción explícita y sustitución |
| 2PC | `.sigtec/coordinador.sqlite3` y comprobantes locales PostgreSQL | Central y campus del usuario |

Inicie el Compose con el proyecto que creó sus volúmenes. En una instalación existente, `docker compose up -d --wait` aplica el archivador y puede reiniciar los contenedores. Ejecute `bash scripts/recuperar_2pc.sh inicializar` para instalar las tablas auxiliares sin vaciar volúmenes. El SQL se ejecuta también en instalaciones desde cero. Use Git Bash en Windows y Python 3.9+ en el host.

## 2. Respaldos lógicos, restauración y roles

```bash
bash scripts/respaldos/respaldo_logico.sh todos
bash scripts/respaldos/respaldo_logico.sh sancarlos --esquema sancarlos
bash scripts/respaldos/respaldo_logico.sh sancarlos --listar
bash scripts/respaldos/restaurar_logico.sh sancarlos "$ID_LOGICO"
docker exec "$COPIA_LOGICA" psql -X -p 55432 -U postgres -d sigtec_restaurada \
  -c 'SELECT id,nombre,ST_AsText(geom),ST_SRID(geom) FROM sancarlos.puntos_interes ORDER BY id LIMIT 5'
```

Cada comando de generación imprime `nodo id`. El directorio temporal `.partial` se publica solo después de verificar que el catálogo se puede leer y calcular SHA-256 de `base.dump` y `globales.sql`. El manifiesto registra origen, base, alcance, fechas, versión, bytes y archivos. La restauración vuelve a validar la integridad.

La selección de un esquema SIG-TEC incluye sus dependencias conocidas. Los esquemas de campus y `auth` incluyen `sig` y `public` (catálogos y estilos). `capas` incluye además los cinco esquemas geográficos. La copia parcial prepara PostGIS y pgcrypto antes de restaurar. Si se agrega un esquema con dependencias externas, use el respaldo completo o adapte la selección.

El comando de restauración crea un contenedor sin red ni puertos publicados y una base nueva `sigtec_restaurada`. `pg_restore` restaura en una transacción y omite publicaciones, suscripciones, ownership, ACL y tablespaces. La copia permanece disponible para inspección. Deténgala mediante `docker stop "$COPIA_LOGICA"` al terminar. Las corridas sobre los seis nodos son secuenciales. Cada dump tiene su propia instantánea y `globales.sql` se genera aparte.

**Objetos globales en un entorno limpio.** Cree una instancia desechable PostGIS 16 con `--network none`, un volumen nuevo y el mismo nombre de superusuario inicial que el clúster de origen. PostgreSQL 16 puede exigir que ese rol sea el otorgante de membresías predefinidas. Revise `globales.sql` en privado y prepare las rutas de cada tablespace que vaya a conservar. El clúster vacío ya tiene el superusuario inicial. Omita su `CREATE ROLE` y conserve la credencial inicial omitiendo su `ALTER ROLE`. Revise por separado cualquier otro conflicto de roles.

Si el superusuario es `postgres`, monte el directorio del respaldo en `/respaldo` de solo lectura y ejecute estos comandos dentro de la instancia aislada.

```bash
set -o pipefail
sed -E '/^CREATE ROLE postgres;$/d; /^ALTER ROLE postgres WITH /d' /respaldo/globales.sql |
  psql -Xq -v ON_ERROR_STOP=1 -U postgres -d postgres
```

Coteje los roles y membresías antes de usar una restauración que preserve propietarios y ACL. Proteja el dump y los objetos globales mediante permisos de directorio o ACL NTFS. Los archivos pueden contener verificadores de contraseña, datos privados y cadenas de conexión.

Fuentes. [Respaldo SQL](https://www.postgresql.org/docs/16/backup-dump.html) · [pg_dump](https://www.postgresql.org/docs/16/app-pgdump.html) · [pg_dumpall](https://www.postgresql.org/docs/16/app-pg-dumpall.html) · [pg_restore](https://www.postgresql.org/docs/16/app-pgrestore.html).

## 3. Respaldo físico y WAL

```bash
bash scripts/respaldos/respaldo_fisico.sh todos
bash scripts/respaldos/respaldo_fisico.sh sancarlos --listar
bash scripts/respaldos/respaldo_fisico.sh sancarlos --verificar "$ID_FISICO"
bash scripts/respaldos/verificar_wal.sh todos --rotar
bash scripts/respaldos/verificar_wal.sh sancarlos --esperar "$SEGMENTO" --timeout 45
```

`pg_basebackup -Fp -X stream` utiliza el rol `replicador` por el socket Docker con la regla local de replicación existente. El manifiesto identifica nodo, clúster, timeline, versión, fechas y rangos de WAL. El SHA-256 del manifiesto nativo permite revalidarlo y `pg_verifybackup` comprueba archivos y WAL. Los slots operativos de replicación lógica se recrean después de sustituir un nodo.

El archivador usa rutas por identificador de clúster, copia a un temporal y publica por renombre. Si encuentra el mismo nombre, compara los bytes. La herramienta muestra la configuración, `pg_stat_archiver`, el espacio y los archivos incompletos. `--rotar` genera WAL, llama a `pg_switch_wal()` y comprueba el segmento final y su tamaño antes de vencer el plazo. Si aparecen errores, compruebe espacio, permisos del bind y sincronización de carpetas en Docker Desktop. Los archivos planos del archivador anterior quedan en la raíz de cada nodo. Para iniciar una cadena por identidad, fuerce rotación y tome un respaldo físico nuevo. Conserve los respaldos y WAL antiguos juntos si necesita recuperaciones anteriores a la migración y puede acreditar su clúster.

La operación física automatizada usa el layout de Compose de SIG-TEC y requiere un nodo accesible para cotejar la identidad del clúster. Si el nodo usa tablespaces externos, prepare un procedimiento con mapas de rutas y almacenamiento independiente.

**Retención.** Conserve al menos un respaldo físico verificado anterior a la ventana de PITR que quiere garantizar, todos los segmentos requeridos desde ese respaldo hasta el último objetivo y el historial de timelines. Antes de retirar una cadena, compruebe que dispone de otra restaurable y pruebe su alcance. Revise capacidad periódicamente. Los scripts conservan los archivos hasta que un administrador decida su retiro.

Fuentes. [pg_basebackup](https://www.postgresql.org/docs/16/app-pgbasebackup.html) · [pg_verifybackup](https://www.postgresql.org/docs/16/app-pgverifybackup.html) · [Configuración WAL](https://www.postgresql.org/docs/16/runtime-config-wal.html).

## 4. PITR y sustitución controlada

```bash
bash scripts/respaldos/recuperar_pitr.sh aislar sancarlos "$ID_FISICO" "$FECHA_ISO_CON_ZONA" "$TIMELINE"
docker exec "$COPIA_PITR" psql -X -p 55432 -U postgres -d sigtec \
  -c 'SELECT pg_is_in_recovery(),pg_get_wal_replay_pause_state(),pg_last_xact_replay_timestamp()'
docker logs --tail 35 "$COPIA_PITR"
bash scripts/respaldos/recuperar_pitr.sh promover "$COPIA_PITR"
bash scripts/respaldos/recuperar_pitr.sh sustituir sancarlos "$COPIA_PITR" \
  --confirmar sancarlos --escrituras-detenidas
```

Introduzca una hora posterior al fin del respaldo con zona explícita, por ejemplo `2026-11-27T20:00:00-06:00` con el valor que corresponda a la corrida. La copia verifica nodo, versión, sistema y timeline, restaura a un volumen nuevo y usa `recovery.signal` y `restore_command` con el archivo montado en solo lectura. Corre en `--network none`, por socket en el puerto 55432, con archivado y workers lógicos deshabilitados. PostgreSQL debe confirmar el objetivo pausando la reproducción. Antes de promover, consulte los registros y geometrías esperados. Si quedan WAL insuficientes, el objetivo es anterior al respaldo o la copia resulta incompatible, el procedimiento termina con error y conserva el nodo activo.

Reserve una ventana de mantenimiento y detenga las escrituras y las sesiones de QGIS o psql. Confirme el nodo con ambos argumentos. El coordinador conserva un bloqueo del sistema operativo y audita los preparados, los comprobantes y los usuarios centrales contra los roles de campus. También compara los usuarios, membresías y verificadores de credenciales del nodo recuperado con el activo en memoria. Una discrepancia requiere conciliación manual antes de sustituir.

Durante el corte se registran fechas y avances. Se preserva el máximo del ID de campus a partir de datos visibles y las secuencias original y recuperada. Se pausan las suscripciones afectadas, se espera que terminen sus workers y se detiene únicamente el nodo elegido del sistema activo. El script identifica su volumen mediante Docker, copia el clúster detenido a `sigtec-original-<id>-datos` y compara la copia. Con ambos volúmenes detenidos verifica identidad, permisos y archivos antes de instalar los datos recuperados. Tras el arranque verifica salud, suscripciones deshabilitadas, secuencias y réplica. Archiva y compara el archivo `.history` generado durante la promoción aislada y confirma un segmento de la nueva timeline.

En una sustitución interrumpida, mantenga la ventana y conserve el diario, `.sigtec/mantenimiento`, el volumen original y la copia PITR. Determine la última etapa y examine las monturas con `docker inspect pg-<nodo>`. Si ya hubo cambios de topología, compruebe qué datos propietarios y qué timeline conserva el nodo operativo. Con el nodo correcto saludable, puede reconstruir las réplicas mediante el procedimiento del apartado siguiente. Retire la marca de mantenimiento por intervención administrativa únicamente tras validar las seis instancias, WAL y `bash scripts/recuperar_2pc.sh auditar`. Si la copia operativa es inutilizable, preserve evidencia y planifique una nueva sustitución fuera de línea con revisión de la topología y de las decisiones 2PC.

Cada campus aporta su estado propietario y el central su estado de autenticación y estilos. Recuperar una única instancia puede descartar cambios posteriores de ese propietario. Los otros nodos conservan sus datos propietarios y reconstruyen sus réplicas a partir del estado disponible de cada fuente. La comparación de IDs protege los valores detectables en secuencias y réplicas.

Fuente. [Archivado continuo y PITR](https://www.postgresql.org/docs/16/continuous-archiving.html).

## 5. Resincronización

```bash
bash scripts/respaldos/resincronizar_nodo.sh --verificar
bash scripts/respaldos/resincronizar_nodo.sh sancarlos --confirmar sancarlos --escrituras-detenidas
```

La operación manual toma respaldos lógicos de los seis nodos. Detiene los workers de las suscripciones afectadas y reconstruye la replicación geográfica de dos niveles con `configurar_replicacion.sh remontar`. Se reutilizan los contratos que permiten desasociar una suscripción si su slot desapareció. La limpieza de slots de copia inicial se restringe a la identidad de cada suscripción SIG-TEC. El vaciado se limita a las réplicas. Para recuperar un campus se reconstruye su copia de estilos desde el central. La recuperación del central reconstruye las cinco. Se comprueban suscripciones, workers, slots activos, contadores de errores y huellas de 40 tablas y de estilos, ordenadas por el ID con SHA-256 por fila.

Los contadores de PostgreSQL son acumulativos. Para suscripciones recién creadas se exige cero errores. En las demás se comparan dos lecturas y se informa el historial existente para detectar errores nuevos sin cambiar las estadísticas.

## 6. Two-Phase Commit

```mermaid
stateDiagram-v2
    [*] --> STARTED
    STARTED --> PREPARING
    PREPARING --> PREPARED
    PREPARED --> COMMIT_DECIDED
    STARTED --> ROLLBACK_DECIDED
    PREPARING --> ROLLBACK_DECIDED
    PREPARED --> ROLLBACK_DECIDED
    COMMIT_DECIDED --> COMMITTING
    ROLLBACK_DECIDED --> ROLLING_BACK
    COMMITTING --> COMMITTED
    ROLLING_BACK --> ROLLED_BACK
    COMMITTING --> IN_DOUBT
    ROLLING_BACK --> IN_DOUBT
    IN_DOUBT --> COMMITTING
    IN_DOUBT --> ROLLING_BACK
```

Cada GID queda registrado en SQLite antes de hacer trabajo remoto. El central llama a `auth.fn_crear_usuario` y el campus crea el rol `LOGIN` en `sigtec_editor` o `sigtec_lectura`. Cada participante inserta un comprobante dentro de su misma transacción y la prepara. El coordinador registra COMMIT únicamente después de comprobar ambos preparados. SQLite usa transacciones con `synchronous=FULL` y un disparador que impide cambiar una decisión grabada. Si falta una decisión, la recuperación registra ROLLBACK. Los GID se serializan con un cerrojo PostgreSQL. Antes de resolver un rollback se graba una barrera para bloquear preparaciones que lleguen tarde tras una desconexión.

El coordinador confirma los efectos esperados y el comprobante después de `COMMIT PREPARED`. Si un GID ya no aparece y falta el comprobante, conserva el estado pendiente ante una decisión COMMIT. Una contradicción, un participante no disponible o un GID ajeno al diario requieren diagnóstico. Las operaciones por comando pueden bloquearse por una transacción preparada. La decisión durable es crítica y la visibilidad en cada nodo se produce de forma independiente. Conserve una copia coherente del SQLite fuera de los volúmenes PostgreSQL y del repositorio, con el coordinador detenido y el directorio protegido. Una copia antigua del diario puede requerir conciliación con los comprobantes al igual que un PITR.

```bash
read -rs -p "Clave SIG-TEC: " clave; printf '\n'
printf '%s' "$clave" | bash scripts/crear_usuario.sh docente --stdin sancarlos consulta "Docente SIG-TEC"
unset clave
bash scripts/recuperar_2pc.sh listar
bash scripts/recuperar_2pc.sh pendientes
bash scripts/recuperar_2pc.sh estado "$TX"
bash scripts/recuperar_2pc.sh resolver "$TX"          # o resolver todos
bash scripts/recuperar_2pc.sh desconocidas
bash scripts/recuperar_2pc.sh auditar
```

Los puntos de inyección existen solo para contenedores etiquetados con el proyecto de laboratorio. El diario no conserva claves. Los scripts usan stdin para enviar los datos a PostgreSQL y minimizan su exposición en el registro de sesión. Reserve Docker y el acceso al socket para administradores de confianza.

Fuentes. [PREPARE TRANSACTION](https://www.postgresql.org/docs/16/sql-prepare-transaction.html) · [COMMIT PREPARED](https://www.postgresql.org/docs/16/sql-commit-prepared.html) · [ROLLBACK PREPARED](https://www.postgresql.org/docs/16/sql-rollback-prepared.html).

## 7. Reproducir pruebas y consultar evidencias

Use una máquina o un motor Docker de laboratorio. Compruebe que no estén ocupados los nombres `pg-*`, puertos 5440–5445, red `sigtec_net` y rutas de respaldo/WAL de esta copia de trabajo. Esos recursos tienen nombres o ubicaciones fijos. Cuando estén libres, ejecute los comandos siguientes desde su copia del repositorio.

```bash
docker compose -p sigtec-respaldos-lab up -d --wait
bash scripts/configurar_estilos.sh
bash scripts/publicar_estilos.sh -m "Versión inicial"
bash scripts/configurar_replicacion.sh
bash scripts/recuperar_2pc.sh inicializar
bash scripts/pruebas/probar_2pc.sh
bash scripts/pruebas/probar_respaldos.sh
bash scripts/pruebas/probar_recuperacion.sh --sustituir --confirmar sancarlos
bash scripts/pruebas/probar_recuperacion.sh --sustituir --confirmar central
bash scripts/pruebas/probar_integracion.sh
```

La prueba PITR también tiene un modo `--solo-aislado`. Los casos de 2PC que confirman crean cuentas sintéticas. El simulacro conserva la copia recuperada y el volumen original. Revise el espacio en disco antes de repetir las corridas. Las pruebas originales de replicación esperan tres edificios de ejemplo por campus en la instalación de laboratorio.

Este ejemplo captura la fecha, el comando y la salida con su código de error.

```bash
mkdir -p .sigtec/evidencia
set -o pipefail
{ date -Iseconds; bash scripts/pruebas/probar_recuperacion.sh --sustituir --confirmar sancarlos; } \
  2>&1 | tee .sigtec/evidencia/pruebas-pitr-sancarlos.log
```

### Resultados de la sesión

Entorno de ejecución del 27 de noviembre de 2026, hora de Costa Rica. Windows con Git Bash, Python 3.14.3, Docker Desktop y seis contenedores `postgis/postgis:16-3.4` bajo el proyecto `sigtec-respaldos-lab`. El laboratorio usó los puertos 5440–5445, su propia red y volúmenes nuevos. El motor PostgreSQL observado fue 16.4.

Los logs completos quedaron en `.sigtec/evidencia/`. Las correcciones de la sesión abarcaron las dependencias de las restauraciones parciales, la forma de representar UTC en `recovery_target_time`, la restauración de las membresías predefinidas de PostgreSQL 16 y las invocaciones de prueba en Git Bash. El error de Bash después de la primera sustitución se conservó junto con el diario que muestra que el nodo había arrancado y convergido. Se volvió a ejecutar la prueba con el script guardado antes de iniciar la corrida.

| Prueba | PASS | FAIL | Evidencia local |
|---|---:|---:|---|
| Respaldos, restauración lógica y WAL | 20 | 0 | `pruebas-respaldos-verificado.log` |
| Revalidación física de los seis nodos | 6 | 0 | `verificacion-fisica-seis.log` |
| Inicialización idempotente de 2PC en clúster nuevo | 1 | 0 | Primera comprobación en `init-y-globales.log` |
| Restauración de roles y membresías en clúster limpio | 1 | 0 | `globales-restaurados.log` |
| PITR y sustitución de San Carlos | 27 | 0 | `pruebas-pitr-sancarlos.log` y `sustituir-sancarlos-O2YoHRaP.log` |
| PITR y sustitución del central | 16 | 0 | `pruebas-pitr-central.log` y `sustituir-central-FfG3vAJk.log` |
| 2PC, autenticación e inyección de fallos tras ambos PITR | 37 | 0 | `pruebas-2pc-verificado.log` |
| Integración, cuentas demo, vistas, estilos y auditoría | 22 | 0 | `pruebas-integracion.log` |
| Replicación original completa | 93 | 0 | `pruebas-integracion.log`, subtotal de Gabo |
| Replicación original rápida | 33 | 0 | `pruebas-integracion.log`, subtotal de Gabo |
| Convergencia con un contador histórico de desconexión | 1 | 0 | `convergencia-final-verificada.log` |
| Resincronización independiente, con respaldos de los seis nodos | 1 | 0 | `resincronizacion-manual.log` |

El bloque de revalidación física repite el respaldo central incluido en la primera fila y comprueba explícitamente los otros cinco. El bloque de integración contabiliza una comprobación para cada ejecución del script original. Los dos subtotales muestran las comprobaciones internas de ese script.

**San Carlos.** El respaldo `20261128T024335Z-aRd7enL2` se tomó en timeline 2. A (`3000000080`) y B (`3000000081`) se insertaron posteriormente. El objetivo fue `2026-11-27T20:44:21.743793-06:00`. PostgreSQL leyó los segmentos de la timeline 2 y pausó en `0/15001770` antes del commit de B. Tras sustituir y resincronizar, los seis nodos mostraron A con su geometría y B ausente. Se verificaron las ocho capas propietarias de cada campus restante, los estilos, el historial `00000003.history` y el segmento `000000030000000000000015`. Una nueva edición por vista obtuvo el ID `3000000113` y se replicó a los seis nodos. El volumen original se conservó como `sigtec-original-074b61c6b0e34e7e-datos`.

**Central.** El respaldo `20261128T025300Z-MOeUBVVU` precedió a los estilos de prueba A (ID 9) y B (ID 10). El objetivo fue `2026-11-27T20:53:43.001585-06:00`. La copia pausó en `0/10001070`, conservó A y excluyó B. Tras la sustitución, se reconstruyeron las cinco suscripciones de estilos. Se verificó A presente y B ausente en los seis nodos, además de las huellas de las ocho capas propietarias de cada campus. Se archivaron `00000002.history` y `000000020000000000000010`. El volumen original se conservó como `sigtec-original-05875edb2cea46a1-datos`.

**2PC.** El caso D, `acf6098475ee408486b9fc69ccc576d5`, dejó ambos participantes preparados antes de decidir y recuperó ROLLBACK. En el caso F, `f920485cb54f4cf9abee3c80c14995f0`, el central ya tenía comprobante y San Carlos seguía preparado. En el caso G, `b6cd88179bb4468e8cf0ce2ccf5e3a64`, el coordinador descartó la respuesta del central y la recuperación usó el comprobante para mantener COMMIT. La suite verificó autenticación real de usuarios editor y consulta, resolución idempotente y detección de un GID ajeno. La auditoría final comprobó cero transacciones preparadas o pendientes.

La parada deliberada del caso C interrumpió una conexión lógica y dejó `sub_central_sancarlos=1/0` en el central. La verificación corregida comprobó que el contador permaneció estable, el worker volvió a estar activo y los datos y estilos convergieron.

PyQGIS sin interfaz queda pendiente por falta del entorno QGIS en este equipo. Ejecute `python-qgis plugin/dev/pruebas_headless.py --replicacion` desde OSGeo4W Shell. Para la prueba manual, instale el complemento, inicie sesión con el editor demo, compruebe que cargan las ocho capas y sus estilos, guarde una edición propia y verifique el rechazo al editar otro campus. Consulte [el módulo de Samuel](03_plugin_y_estilos.md).
