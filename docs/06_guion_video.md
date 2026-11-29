# SIG-TEC — Guion de demostración (10 minutos)

## Preparación

Abra QGIS con el complemento SIG-TEC, una terminal Git Bash en la raíz, otra terminal con las evidencias y el diagrama de arquitectura. Prepare el usuario demo de San Carlos, una capa visible y una edición desechable. Detenga las sesiones de escritura antes de cualquier sustitución confirmada.

Ejecute con antelación las pruebas completas de respaldos, recuperación e integración en el laboratorio. Use los manifiestos, el diario de sustitución y los logs de esas corridas. Anote el ID del respaldo, la hora objetivo con zona, los IDs A y B, el nombre de la copia PITR y el GID de una recuperación 2PC. Identifique verbalmente las operaciones realizadas con antelación y qué comprobaciones ejecuta en vivo.

| Tiempo | Ventana y acción | Qué explicar y mostrar |
|---|---|---|
| 00:00–00:30 | Portada e informe integrado | Presentar SIG-TEC, los tres integrantes y el objetivo de consultar y editar información geográfica institucional. |
| 00:30–01:30 | Diagrama y terminal. Ejecutar `docker compose -p sigtec-respaldos-lab ps` | Mostrar seis contenedores saludables y los puertos 5440–5445. Señalar que cada campus escribe su esquema y el central consolida. |
| 01:30–02:30 | QGIS y consola SQL | Iniciar sesión como `editor_sancarlos`. Mostrar cómo `auth.fn_login` devuelve campus y rol. Mostrar SRID 5367 en propiedades de la capa y el rango de IDs de San Carlos. |
| 02:30–04:00 | Mapa y tabla de atributos QGIS | Editar un punto del campus local y guardar. Mostrar la persistencia y la restricción al intentar modificar un punto de otro campus. Seleccionar una capa poligonal y mencionar el área calculada. |
| 04:00–05:00 | Terminal y QGIS | Consultar el ID editado en el central y en otro campus. Mostrar el estilo vigente y explicar los dos niveles geográficos y la suscripción de estilos independiente. |
| 05:00–06:30 | Terminal con manifiestos y log de respaldos | Mostrar `base.dump`, el resultado SHA-256 y las líneas de `pg_verifybackup`. Presentar un segmento rotado y su presencia en el directorio por identidad, junto con `pg_stat_archiver`. |
| 06:30–08:15 | Evidencia PITR y mapa | Mostrar el original detenido, el objetivo entre A y B y el resultado en la copia. Mostrar el estado de transferencia interrumpida y la recuperación antes de abreviar con el resultado de convergencia. |
| 08:15–09:30 | Terminal 2PC | Mostrar dos preparados antes de decidir y el rollback de la prueba D. Después mostrar el caso F o G, con COMMIT durable, un comprobante central y un campus preparado, seguido por ambos participantes confirmados. |
| 09:30–10:00 | Resumen de pruebas | Mostrar PASS/FAIL y pruebas de QGIS que se hayan ejecutado. Explicar el alcance de PITR por nodo y el papel del diario en 2PC. |

## Consultas y comandos para copiar

```bash
bash scripts/verificar_nodos.sh
bash scripts/respaldos/respaldo_logico.sh sancarlos --listar
bash scripts/respaldos/respaldo_fisico.sh sancarlos --listar
bash scripts/respaldos/verificar_wal.sh sancarlos
bash scripts/recuperar_2pc.sh estado "$TX"
```

Estos comandos muestran suscripciones y estilos sin imprimir cadenas de conexión.

```bash
docker exec pg-sancarlos psql -X -U postgres -d sigtec -c \
  "SELECT subname,pid IS NOT NULL AS activo FROM pg_stat_subscription;"
docker exec pg-central psql -X -U postgres -d sigtec -c \
  "SELECT capa,stylename FROM sig.v_estilos WHERE vigente ORDER BY capa;"
```

En el cuadro PITR, muestre las líneas de `pruebas-pitr-sancarlos.log` que prueban la presencia de A y ausencia de B, el log de parada en el objetivo y el diario de sustitución. La copia aislada puede estar detenida tras el reemplazo. En el cuadro 2PC, muestre el estado intermedio guardado en `pruebas-2pc-verificado.log` y consulte en vivo el estado final del UUID correspondiente. Evite abrir archivos `globales.sql`, `.env`, cadenas de conexión o verificadores de contraseña mientras graba.

La corrida de San Carlos recuperó al objetivo `2026-11-27T20:44:21.743793-06:00`. La consulta en vivo debe devolver A (`3000000080`) y la edición posterior C (`3000000113`). B (`3000000081`) queda fuera del resultado.

```bash
docker exec pg-sancarlos psql -X -U postgres -d sigtec -c \
  "SELECT id,nombre,ST_SRID(geom)
   FROM sancarlos.puntos_interes WHERE id IN (3000000080,3000000081,3000000113)
   ORDER BY id;"
```

Para consultar en vivo el caso F de la sesión, use `bash scripts/recuperar_2pc.sh estado f920485cb54f4cf9abee3c80c14995f0`. Contraste la salida con el estado intermedio del log, donde el central ya tenía comprobante y San Carlos seguía preparado.

Para mostrar la segunda iteración, abra `.sigtec/evidencia/auditoria-2/pitr-offline.log` y `pitr-interrupciones-verificado.log`. Seleccione la línea del original detenido, los dos SHA-256 iguales, `TRANSFER_IN_PROGRESS`, el rechazo HBA de un editor y `COMPLETED`. Estas operaciones se ejecutaron antes de grabar. En el video basta recorrer las evidencias y consultar A y B en vivo con sus IDs `3000000117` y `3000000118`.
