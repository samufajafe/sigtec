# SIG-TEC — Sistema Distribuido de Gestión de Información Geográfica de los Campus del TEC

Proyecto 3 · Bases de Datos II · TEC San Carlos · Entrega: lunes 30/11/2026 08:00

Equipo: Samuel · Gabo · Justin — ver [división del trabajo](docs/00_division_trabajo.md).

## Requisitos
- Docker Desktop (o Docker Engine + compose v2)
- Bash (Git Bash en Windows) y Python 3.9+ para el coordinador 2PC
- QGIS 3.34+ o 4.x (el complemento funciona con ambos)
- En Windows: clonar con `git config core.autocrlf input` (los `.sh` deben quedar en LF).

## Levantar los 6 nodos
```bash
cp .env.example .env          # opcional: cambiar contraseñas
docker compose up -d
docker compose ps             # esperar a que los 6 estén "healthy"
./scripts/verificar_nodos.sh
```
La primera vez cada nodo ejecuta `initdb/00_sigtec_init.sh`, que crea extensiones, catálogos, las 8 capas en los 5 esquemas, roles, usuarios demo, datos de ejemplo y la tabla de estilos `layer_styles`.

Después, una sola vez (los scripts se pueden repetir sin problema):
```bash
./scripts/configurar_estilos.sh                        # suscripciones de estilos central -> campus
./scripts/publicar_estilos.sh -m "Versión inicial"     # estilos de plugin/sigtec/estilos al central
./scripts/configurar_replicacion.sh                    # replicación Nivel 1 + Nivel 2 y vistas capas.*
./scripts/pruebas/probar_replicacion.sh --rapido       # opcional: comprueba replicación, vistas y permisos
```

## Complemento QGIS
```powershell
powershell -ExecutionPolicy Bypass -File plugin\instalar_windows.ps1   # al perfil de QGIS (QGIS3 y/o QGIS4)
powershell -ExecutionPolicy Bypass -File plugin\empaquetar_zip.ps1     # dist\sigtec-<versión>.zip
```
Activar *SIG-TEC* en *Complementos › Administrar e instalar complementos*. Detalle en [docs/03_plugin_y_estilos.md](docs/03_plugin_y_estilos.md).

> Los scripts de init **solo corren con el volumen vacío**. Para incorporar el módulo de respaldos en volúmenes existentes, aplique el Compose con el mismo proyecto y ejecute la inicialización 2PC de la sección siguiente.
>
> Un nodo aparece `healthy` solo cuando terminó su init completo. Si queda `unhealthy`, revisar `docker logs pg-<nodo>`.

## Conexión desde QGIS / psql
| Nodo | Puerto | Usuario demo |
|---|---|---|
| central | 5440 | `sigtec_login` / `login2026` (solo `auth.fn_login`) |
| cartago | 5441 | `editor_cartago` / `Tec2026!` |
| sanjose | 5442 | `editor_sanjose` / `Tec2026!` |
| sancarlos | 5443 | `editor_sancarlos` / `Tec2026!` |
| alajuela | 5444 | `editor_alajuela` / `Tec2026!` |
| limon | 5445 | `editor_limon` / `Tec2026!` |

También existen `consulta_<campus>` (solo lectura). Superusuario: `postgres/postgres`. Base de datos: `sigtec`.

Prueba rápida de login:
```bash
psql -h localhost -p 5440 -U sigtec_login -d sigtec -c "SELECT * FROM auth.fn_login('editor_sancarlos','Tec2026!')"
```

Este comando crea un usuario por 2PC en el central y su campus.
```bash
./scripts/crear_usuario.sh samuel 'MiClave1!' sancarlos editor "Samuel ..."
```

Use la entrada estándar para introducir la clave.

```bash
read -rs -p "Clave SIG-TEC: " clave; printf '\n'
printf '%s' "$clave" | bash scripts/crear_usuario.sh samuel --stdin sancarlos editor "Samuel ..."
unset clave
```

## Transacciones, respaldos y recuperación

Ejecute estos comandos desde Git Bash o Bash en la raíz del repositorio.

```bash
docker compose up -d --wait                         # use el proyecto Compose original
bash scripts/recuperar_2pc.sh inicializar           # registra el diario y los seis clústeres
bash scripts/recuperar_2pc.sh registro
bash scripts/recuperar_2pc.sh pendientes
bash scripts/recuperar_2pc.sh resolver todos
bash scripts/respaldos/respaldo_logico.sh todos
bash scripts/respaldos/respaldo_logico.sh sancarlos --esquema sancarlos
bash scripts/respaldos/respaldo_logico.sh sancarlos --listar
bash scripts/respaldos/restaurar_logico.sh sancarlos "$ID_LOGICO"
bash scripts/respaldos/verificar_wal.sh todos --rotar
bash scripts/respaldos/respaldo_fisico.sh todos
bash scripts/respaldos/respaldo_fisico.sh sancarlos --verificar "$ID_FISICO"
bash scripts/respaldos/recuperar_pitr.sh aislar sancarlos "$ID_FISICO" "$FECHA_ISO_CON_ZONA" "$TIMELINE"
bash scripts/respaldos/resincronizar_nodo.sh --verificar
bash scripts/respaldos/inventario.sh
```

Los respaldos imprimen `nodo id`. Elija el ID, una fecha posterior al respaldo físico con WAL disponible y la timeline registrada. Con el registro de instalación disponible, PITR puede aislar una copia con el nodo original detenido. Promueva y sustituya por separado durante mantenimiento. La sustitución y la resincronización bloquean conexiones ordinarias hasta concluir su validación.

Conserve el directorio de estado original. `SIGTEC_ESTADO` permite definirlo antes de vincular por primera vez el despliegue. Un directorio vacío o ajeno no puede administrar nodos ya vinculados. Si se interrumpe el mantenimiento, consulte `bash scripts/recuperar_2pc.sh recuperacion estado` y use `reanudar --confirmar <nodo>` según la guía.

Los comandos de operación, la preparación de un laboratorio identificado para las pruebas y la recuperación de incidentes están en [Transacciones, respaldos y recuperación](docs/04_transacciones_respaldos.md). Consulte también el [informe integrado](docs/05_informe_final.md) y el [guion del video](docs/06_guion_video.md).

## Estructura
```
docker-compose.yml        6 nodos PostGIS (central + 5 campus)
config/pg_hba.conf        acceso por red y replicación
initdb/00_sigtec_init.sh  orquesta la inicialización según NODO_TIPO / CAMPUS_ID
sql/comun/                extensiones, catálogos, modelo de capas, roles (todos los nodos)
sql/central/              esquemas réplica, autenticación, usuarios demo
sql/campus/               esquema propio + réplicas, usuarios del nodo, datos ejemplo
sql/estilos/              (Samuel) layer_styles, versiones de estilos, publicación pub_estilos
sql/replicacion/          (Gabo) publicaciones y suscripciones
sql/vistas/               (Gabo) vistas capas.* + INSTEAD OF
plugin/                   (Samuel) complemento PyQGIS
  sigtec/                   el complemento (estilos/*.qml de respaldo, config.json)
  dev/                      vistas TEMPORALES, generadores de estilos/icono, pruebas sin interfaz
  *.ps1                     instalar en el perfil de QGIS / generar el .zip
scripts/                  verificar_nodos, crear_usuario, configurar_estilos, publicar_estilos,
                          configurar_replicacion
scripts/pruebas/          replicación, vistas, permisos, respaldos, 2PC e integración
scripts/respaldos/        (Justin) respaldo lógico/físico, WAL, PITR y resincronización
scripts/transacciones/   (Justin) coordinador 2PC y diario local de decisiones
docs/                     arquitectura y documentación
```

La arquitectura completa y los contratos entre módulos están en [docs/01_arquitectura.md](docs/01_arquitectura.md). La replicación y las vistas se explican en [docs/02_replicacion_vistas.md](docs/02_replicacion_vistas.md).
