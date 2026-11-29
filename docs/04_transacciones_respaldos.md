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

La generación física usa el layout de Compose de SIG-TEC y requiere un nodo accesible. Para recuperar a partir de una copia anterior, PITR puede cotejar la identidad con el registro local, el manifiesto y `pg_controldata`, incluso si el servidor original ya no responde. Si el nodo usa tablespaces externos, prepare un procedimiento con mapas de rutas y almacenamiento independiente.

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

Reserve la ventana y confirme el nodo con ambos argumentos. El mismo coordinador conserva el bloqueo del sistema operativo en la sustitución, resincronización e intervenciones 2PC. Activa y sondea una barrera HBA antes de calcular huellas y máximos. Audita los preparados, los comprobantes y los usuarios centrales contra los roles de campus. También compara los usuarios, membresías y verificadores de credenciales del nodo recuperado con el original en memoria. Una discrepancia requiere conciliación manual antes de sustituir.

Durante el corte se registran fechas y avances. Se preserva el máximo del ID de campus a partir de datos visibles y las secuencias original y recuperada. Se pausan las suscripciones afectadas, se espera que terminen sus workers y se detiene únicamente el nodo elegido del sistema activo. El script identifica su volumen mediante Docker, copia el clúster detenido a `sigtec-original-<id>-datos` y compara la copia. Con ambos volúmenes detenidos verifica identidad, permisos y archivos antes de instalar los datos recuperados. Tras el arranque verifica salud, suscripciones deshabilitadas, secuencias y réplica. Archiva y compara el archivo `.history` generado durante la promoción aislada y confirma un segmento de la nueva timeline.

En una sustitución interrumpida, conserve el diario, la marca, el volumen original y la copia PITR. Use los comandos de recuperación de la sección 8. El coordinador registra cada fase y retira la barrera tras verificar el resultado.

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

### Resultados de la primera iteración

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

## 8. Operación y recuperación tras la segunda auditoría

### Identidad de instalación y diario

```bash
bash scripts/recuperar_2pc.sh inicializar
bash scripts/recuperar_2pc.sh registro
bash scripts/recuperar_2pc.sh inicializar --actualizar-configuracion
```

El primer operador autorizado debe inicializar desde el directorio que conserva el SQLite de la instalación. Defina `SIGTEC_ESTADO` antes del primer registro si necesita otra ubicación. El coordinador vincula la ruta canónica y un UUID de despliegue al registro local y a una tabla administrativa de cada PostgreSQL. La tabla queda fuera de las publicaciones. Se verifica en combinación con el identificador del clúster, el proyecto, los montajes, la base y el usuario. La autorización de PostgreSQL identifica al coordinador. Las decisiones COMMIT y ROLLBACK siguen en el diario local durable. El comando de actualización explícita acepta cambios de imagen o de montajes de respaldo y WAL para el mismo clúster. Un clúster con otro identificador requiere una nueva instalación o una reconciliación administrativa.

Conserve una copia coherente del SQLite en almacenamiento privado y restáurela en el directorio autorizado. Tras una pérdida del diario, pause la administración, inventaríe comprobantes y preparados en los seis nodos y recupere una copia autenticada del diario. Si las decisiones siguen incompletas, haga la conciliación administrativa o escale al responsable del sistema. Los comprobantes parciales no permiten deducir una decisión global.

### PITR sin una conexión SQL al original

`aislar` normaliza en Python la fecha ISO 8601 con zona explícita. Usa el registro autorizado, coteja los metadatos Docker disponibles y lee el control del original de solo lectura cuando existe. La copia de base debe superar el cotejo con su control nativo, el manifiesto y `pg_verifybackup`. La recuperación requiere que el servidor aislado informe y registre la pausa en el objetivo solicitado.

La promoción mantiene la copia aislada. Si el original está detenido limpiamente y sus datos son verificables, la sustitución puede arrancarlo temporalmente bajo la barrera HBA, repetir la auditoría y leer sus secuencias antes de preservarlo y aplicar la copia. Durante el aislamiento no se arranca ni se modifica el original. Si su control es ilegible, está averiado o las evidencias contradicen el diario, conserve la copia aislada. Los máximos visibles en las réplicas son cotas inferiores y pueden omitir IDs emitidos o recursos eliminados. La reincorporación requiere reconstruir esos máximos y conciliar permisos y decisiones explícitamente antes de volver a habilitar las escrituras.

### Barrera y exclusión

El coordinador y el modo de escritura de `resincronizar_nodo.sh` comparten el bloqueo de proceso y el ámbito del diario. La sustitución invoca la resincronización internamente bajo el mismo bloqueo. Los scripts anteriores de montaje y publicación siguen disponibles. Quien los ejecute directamente debe respetar la ventana de mantenimiento.

Las reglas temporales HBA se instalan en los montajes WAL de cada nodo y se cargan antes de las reglas ordinarias. El archivo vive fuera de PGDATA y sigue vigente durante el arranque de un nodo sustituido. El coordinador prueba rechazos reales por TCP y socket y termina las conexiones ordinarias existentes. Antes de calcular huellas o máximos espera el límite de autenticación para volver a comprobar y cerrar conexiones que hubieran empezado antes de la recarga. El acceso administrativo local y el rol de replicación quedan disponibles. Los archivos HBA ordinarios, las contraseñas, los atributos LOGIN y los permisos SQL conservan sus valores. El acceso directo a Docker y al superusuario permite intervenciones fuera de este protocolo y debe mantenerse bajo control administrativo. [Reglas HBA de PostgreSQL 16](https://www.postgresql.org/docs/16/auth-pg-hba-conf.html).

Si un bind antiguo conserva una versión de `config/pg_hba.conf` sin la inclusión, actualice únicamente el servicio afectado dentro del proyecto Compose original. Por ejemplo, `docker compose up -d --force-recreate --no-deps --wait pg-sancarlos` vuelve a montar la configuración conservando el volumen existente.

### Sustituciones interrumpidas

```bash
bash scripts/recuperar_2pc.sh recuperacion estado
bash scripts/recuperar_2pc.sh recuperacion reanudar --confirmar sancarlos
bash scripts/recuperar_2pc.sh recuperacion original --confirmar sancarlos
bash scripts/recuperar_2pc.sh recuperacion cancelar --confirmar sancarlos
```

El diario JSON durable registra el nodo, el despliegue, la fase, la barrera, los nombres de los volúmenes, las timelines y las sumas de los volúmenes preservados. Se conserva como `mantenimiento-<id>.json` tras concluir. Si muere el coordinador, el sistema operativo libera el bloqueo y la marca impide iniciar otra operación. Una reanudación espera a que termine el trabajador registrado de Bash o Docker antes de tocar sus recursos.

- `reanudar` reintenta una transferencia a partir de copias verificadas o completa el arranque y la resincronización según la fase.
- `original` restaura el volumen original conservado si todavía no se intentó arrancar el destino. Desde `STARTING`, la salida automática es completar la recuperación por delante y verificar la topología.
- `cancelar` permite cerrar una activación interrumpida antes de tocar la topología. Comprueba convergencia y 2PC antes de levantar la barrera.

Un error de verificación mantiene el estado de recuperación. Examine las monturas y conserve las dos copias. Si también falla el arranque de diagnóstico, se requiere intervención administrativa. Evite retirar las reglas temporales mientras quede una fase destructiva o una reconstrucción sin validar.

### Inventario y pruebas

```bash
bash scripts/respaldos/inventario.sh
bash scripts/pruebas/probar_auditoria_pitr.sh --fuera-de-linea
bash scripts/pruebas/probar_auditoria_pitr.sh --incompatible
bash scripts/pruebas/probar_auditoria_wal.sh
source scripts/transacciones/python.sh
"${PYTHON[@]}" scripts/pruebas/probar_auditoria_2pc.py 2pc
"${PYTHON[@]}" scripts/pruebas/probar_auditoria_2pc.py barrera
```

El inventario informa los respaldos, los archivos WAL por identidad, las copias incompletas y los recursos Docker auxiliares. Para retirar un contenedor de prueba, compruebe su etiqueta, estado detenido, ausencia en el diario activo y ausencia de referencias de otras operaciones. Revise su volumen por separado y preserve los volúmenes originales, los respaldos válidos y la cadena de WAL que necesita la ventana de recuperación.

### Evidencias de la segunda iteración

Las pruebas se ejecutaron el 28 de noviembre de 2026, hora de Costa Rica, sobre `sigtec-respaldos-lab`, con PostgreSQL 16, PostGIS 3.4 y Docker Desktop desde Windows. Las salidas nuevas están en `.sigtec/evidencia/auditoria-2/`. Las evidencias de la primera iteración conservan sus rutas anteriores.

San Carlos se recuperó con el contenedor original detenido al objetivo `2026-11-28T17:40:39.061732-06:00`. El volumen conservó el mismo SHA-256 antes y después del aislamiento. La copia pausó en `0/26001C10`, conservó A (`3000000117`) y excluyó B (`3000000118`). Rechazó un respaldo de Limón y el mismo respaldo tras modificar únicamente su manifiesto para aparentar la identidad registrada de San Carlos. Evidencia en `pitr-offline.log`.

La sustitución `a0c9a7f8494a43b6` conservó `sigtec-original-a0c9a7f8494a43b6-datos`. La prueba interrumpió la transferencia después de escribir `PG_VERSION` y comprobó de solo lectura que faltaba `pg_control`. La reanudación verificó los volúmenes, arrancó en la timeline 4 y mantuvo el rechazo HBA de un editor. Se rechazó restaurar físicamente el original después del intento de arranque. El sistema terminó en `COMPLETED`, con el historial `00000004.history`, el segmento `000000040000000000000026`, A en los seis nodos y B ausente. Evidencia en `pitr-interrupciones-verificado.log`.

La operación `d1d3c602daba49f6` interrumpió una nueva transferencia antes del primer intento de arranque. `recuperacion original` verificó y restauró el volumen preservado. San Carlos conservó la timeline 4 y las huellas de los datos propietarios, y los seis nodos volvieron a converger con sus estilos. La copia candidata quedó aislada en la timeline 5. Evidencia en `volver-al-original.log`.

Las copias de San Carlos y del central anteriores a `2ca5f47e824d40178c7ef15e7c9d0abe` fueron bloqueadas antes de mantenimiento por el comprobante COMMIT faltante. Los contenedores activos conservaron su fecha de arranque y ambas copias permanecieron aisladas. El diario conservó COMMIT. Evidencia en `pitr-incompatible.log`.

El intento inicial detectó una incompatibilidad del sufijo UTC `+00` y terminó antes de crear la copia. En el segundo intento, las seis comprobaciones de aislamiento pasaron. La suite combinada reportó 10 PASS y 12 FAIL porque Windows devolvió un acceso denegado transitorio al renombrar el diario y una sonda posterior creó un volumen vacío. Se comprobó que estaba vacío y que ningún contenedor lo referenciaba antes de retirarlo. La escritura del diario reintenta el renombre atómico y la sonda exige que el volumen exista. La reanudación utilizó la misma operación conservada y pasó sus 17 comprobaciones.

En la prueba de concurrencia, una única creación produjo usuario y rol. Un segundo diario nuevo y uno con UUID ajeno fueron rechazados. Para `506dffe13a9e4c898b7f0cfd62454912`, el central llegó a preparar y el campus aún no había iniciado su preparación. Después del ROLLBACK, el participante tardío ejecutó la ruta real y recibió `PTC01`. La inspección comprobó cero GID, comprobantes, usuarios y roles derivados de esa operación. También se preservó un preparado desconocido, se reportó un comprobante desconocido y SQLite rechazó cambiar COMMIT a ROLLBACK. Evidencia en `concurrencia-2pc.log`.

En la prueba de barrera, un editor confirmó que podía escribir antes de la activación y perdió la sesión al cerrar el acceso. Se rechazaron conexiones nuevas de editor y consulta y siguió operativo el acceso administrativo por socket. La terminación del coordinador liberó su bloqueo de proceso. La barrera siguió vigente, impidió otra resincronización y permitió cerrar mantenimiento después de verificar la topología. El editor pudo volver a escribir y la cuenta de consulta siguió sin permiso de escritura. Evidencia en `barrera-concurrencia.log`.

| Comprobación | PASS | FAIL | Log |
|---|---:|---:|---|
| Aislamiento offline y rechazos, fase del segundo intento | 6 | 0 | `pitr-offline.log` |
| Transferencia interrumpida y reanudación sobre la misma operación | 17 | 0 | `pitr-interrupciones-verificado.log` |
| Restauración del volumen original antes del primer arranque | 4 | 0 | `volver-al-original.log` |
| Rechazo de PITR incompatible con COMMIT | 5 | 0 | `pitr-incompatible.log` |
| Concurrencia y autoridad 2PC | 18 | 0 | `concurrencia-2pc.log` |
| Barrera y bloqueo en conexiones reales | 14 | 0 | `barrera-concurrencia.log` |
| Conflictos y separación WAL en recursos aislados | 3 | 0 | `wal-conflictos.log` |
| Fechas inválidas y normalización UTC | 5 | 0 | `fechas.log` |
| Creación de tablas en una instalación limpia | 1 | 0 | `init-limpio.log` |
| Regresión de respaldos, objetos globales y WAL | 25 | 0 | `regresion-respaldos.log` |
| Regresión 2PC | 37 | 0 | `regresion-2pc.log` |
| Regresión PITR aislado | 13 | 0 | `regresion-pitr-aislado.log` |
| Regresión de integración | 22 | 0 | `regresion-integracion.log` |
| Replicación original completa y rápida | 93 y 33 | 0 | Subtotales de `regresion-integracion.log` |

La integración contabiliza una comprobación por cada ejecución del script de replicación. Los subtotales muestran sus aserciones internas. PyQGIS sigue pendiente de ejecución en un equipo con el entorno QGIS disponible.

La inspección final confirmó seis contenedores saludables, 11 publicaciones, 15 suscripciones habilitadas y 15 slots activos. Las 40 huellas geográficas y los estilos coincidieron en los seis nodos. La auditoría de 2PC informó cero transacciones preparadas, pendientes o contradictorias. La barrera quedó retirada y cinco volúmenes originales permanecieron preservados, dos de esta iteración. Evidencia en `estado-final.log`.
