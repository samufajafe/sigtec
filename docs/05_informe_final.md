# Tecnológico de Costa Rica

## Bases de Datos II · Proyecto 3

**SIG-TEC — Sistema Distribuido de Gestión de Información Geográfica de los Campus del TEC**

- Sede de referencia · San Carlos
- Equipo · Samuel, Gabo y Justin
- Entrega · Lunes 30 de noviembre de 2026, 08:00 de Costa Rica

*Para completar la entrega faltan los apellidos y carnés, el nombre del docente y el enlace al video grabado.*

## 1. Introducción y objetivos

SIG-TEC reúne información geográfica de cinco campus del Tecnológico de Costa Rica y permite editarla desde QGIS. El sistema distribuye las escrituras por campus y consolida los datos para consulta institucional. La arquitectura permite mantener una única fuente de escritura por objeto, consultar todas las capas desde cada sede y administrar usuarios, estilos y recuperación de forma reproducible.

El proyecto busca desplegar un central y cinco nodos operativos, aplicar restricciones espaciales y de acceso, distribuir cambios en dos niveles, integrar la edición por QGIS y demostrar la recuperación mediante PostgreSQL. El equipo organizó las responsabilidades según la [división del trabajo](00_division_trabajo.md).

## 2. Arquitectura distribuida y modelo geográfico (Samuel · 15 %)

El nodo central conserva `auth`, la copia consolidada de las capas y los estilos institucionales. Cartago, San José, San Carlos, Alajuela y Limón tienen cada uno un esquema propietario y cuatro réplicas. El central no tiene un esquema geográfico propietario.

| Nodo | Campus ID | Puerto del host | Función |
|---|---:|---:|---|
| Central | — | 5440 | Autenticación, consolidación y estilos |
| Cartago | 1 | 5441 | Escritura en `cartago` |
| San José | 2 | 5442 | Escritura en `sanjose` |
| San Carlos | 3 | 5443 | Escritura en `sancarlos` |
| Alajuela | 4 | 5444 | Escritura en `alajuela` |
| Limón | 5 | 5445 | Escritura en `limon` |

El modelo incluye edificios, carreteras, aceras, parqueos, zonas verdes, puntos de interés, iluminación y accesibilidad. Según la capa, PostGIS valida tipos de punto, línea o polígono en SRID 5367 (CR05 / CRTM05). Los índices GiST permiten búsquedas espaciales. Las áreas y longitudes se calculan en la base. Las restricciones verifican el campus y el rango de IDs, y una secuencia compartida por las ocho capas del campus asigna IDs de un rango exclusivo. La auditoría registra el usuario y la fecha de la última edición.

## 3. Implementación PostGIS, seguridad y autenticación (Samuel · 15 %)

El Compose despliega PostgreSQL 16 + PostGIS 3.4 con volumen persistente para cada nodo, configuración común y bind mounts por nodo para WAL y respaldos. El init instala extensiones, catálogos, capas y roles, además de usuarios y datos de ejemplo. `sig.nodo_local` registra la identidad del nodo y permite distinguir el esquema local de las réplicas.

El complemento consulta `auth.fn_login` con `sigtec_login`. El central comprueba la contraseña mediante bcrypt y devuelve campus, permisos y datos de conexión. Cada intento queda en la bitácora. QGIS conecta al campus con el rol del usuario. `sigtec_lectura` permite consultar las vistas y `sigtec_editor` habilita la edición en el campus propio. El rol `replicador` cubre las conexiones de replicación y el respaldo físico.

Detalles de implementación y atribución. [Arquitectura distribuida](01_arquitectura.md).

## 4. Replicación lógica y vistas distribuidas (Gabo · 20 %)

1. Cada campus publica su esquema mediante `pub_<campus>`. El central recibe esos cambios en `sub_central_<campus>`.
2. El central publica de nuevo los esquemas recibidos. Cada campus consume los otros cuatro en `sub_<campus>_global`, con `origin=any` para propagar cambios recibidos por el central.

Los cinco esquemas tienen las mismas ocho tablas en cada instancia. `capas.*` combina las cinco copias mediante `UNION ALL`. En el campus, los disparadores `INSTEAD OF` encaminan las operaciones al esquema local, validan permisos y pertenencia, convierten el SRID, protegen el ID y devuelven la fila editada. El central expone vistas de consulta. Las columnas generadas se recalculan al replicar.

El módulo de recuperación reutiliza los scripts de Gabo para reconstruir datos replicados sin vaciar el esquema propietario. Las pruebas originales cubren propagación de INSERT, UPDATE y DELETE, conversiones espaciales, restricciones, permisos y salud de las suscripciones.

Detalles de implementación y resultados de Gabo. [Replicación y vistas](02_replicacion_vistas.md) · [Notas de implementación](notas_gabo.md).

## 5. QGIS, edición y estilos (Samuel · 20 %)

El complemento PyQGIS abre el diálogo de acceso, solicita la conexión al campus y carga las ocho vistas vectoriales. Utiliza `id` como clave, presenta atributos con formularios y valores permitidos, y configura simbología y orden de dibujo. Un editor puede seleccionar una geometría de otro campus para consultarla y recibe un rechazo si intenta modificarla. Las vistas también devuelven el ID asignado al insertar.

El equipo versiona los estilos QML/SLD en `public.layer_styles`. El central los distribuye con `pub_estilos` a las suscripciones `sub_<campus>_estilos`, independientemente de la replicación geográfica. Para cada capa, QGIS carga el estilo vigente desde la base y dispone de un archivo QML local como respaldo.

Detalles de implementación y pruebas de Samuel. [Complemento y estilos](03_plugin_y_estilos.md).

## 6. Transacciones distribuidas, respaldos y recuperación (Justin · 20 %)

### Creación de usuarios con 2PC

La creación de usuarios coordina el registro central y el rol del campus. El coordinador registra los participantes en SQLite, prepara ambas transacciones con comprobantes locales y persiste COMMIT antes de confirmarlas. Si falla antes de decidir, la recuperación persiste ROLLBACK. Si falla después de decidir, reanuda la decisión original. El comprobante de cada nodo distingue un commit ejecutado con respuesta perdida de una transacción cuyo GID desapareció sin evidencia suficiente.

### Estrategia de respaldo y WAL

Los dumps personalizados recuperan una base o un esquema y sus dependencias. Un archivo de objetos globales conserva roles y configuraciones aplicables. Cada respaldo físico es una copia de clúster con WAL transmitido, verificada mediante `pg_verifybackup`. PostgreSQL archiva WAL por nodo y por identidad de clúster, con directorios y manifiestos que permiten distinguir instalaciones y timelines. Las restauraciones lógicas y físicas de prueba se realizan en instancias aisladas.

### Sustitución y vuelta a operación

Para PITR se restaura un respaldo físico, se reproduce el WAL hasta una hora con zona explícita y se inspecciona la copia pausada. El registro de instalación permite hacerlo aunque el original esté detenido. El operador puede promoverla y solicitar la sustitución durante una ventana protegida mediante HBA. El coordinador audita 2PC y roles, conserva una copia verificada del volumen original y registra la etapa de sustitución para reanudarla tras una interrupción. La secuencia local conserva el máximo verificable. La replicación lógica vuelve a copiar las capas desde sus propietarios y los estilos desde el central. Las comprobaciones incluyen contenido con SHA-256, slots y workers activos y continuidad de WAL.

Comandos y recuperación de incidentes. [Transacciones, respaldos y recuperación](04_transacciones_respaldos.md).

## 7. Pruebas, resultados y demostración (Justin · 10 %)

Samuel documentó pruebas del complemento con Qt fuera de pantalla y pruebas de los estilos. Gabo documentó las pruebas de replicación y sus resultados durante su desarrollo. Las validaciones de Justin se ejecutaron con PostgreSQL 16 + PostGIS 3.4 en Windows, sobre un proyecto Compose de laboratorio identificado.

### Primera iteración

La prueba original de Gabo pasó 93 comprobaciones en modo completo y 33 en modo rápido. El envoltorio de integración pasó 22 comprobaciones y verificó las cuentas demo de los cinco campus, las vistas, el contenido de datos y estilos y la auditoría 2PC. Los respaldos de los seis nodos se generaron y verificaron en el laboratorio. Se restauraron una base completa, las dependencias de un esquema geográfico y los objetos globales en entornos aislados.

El simulacro de San Carlos pasó 27 comprobaciones. PostgreSQL recuperó A al objetivo del 27 de noviembre de 2026 a las 20:44:21.743793 de Costa Rica y excluyó B, cuyo commit fue posterior. San Carlos volvió a operar en la timeline 3 y conservó su volumen anterior. Las comprobaciones incluyeron convergencia en los seis nodos, continuidad de estilos y WAL y una edición posterior con un ID superior a los usados antes de sustituir.

El simulacro del central pasó 16 comprobaciones. El central se recuperó en la timeline 2 y se reconstruyeron las cinco suscripciones de estilos desde el estado recuperado. Las capas propietarias de los cinco campus conservaron su contenido y la auditoría 2PC pasó después de la sustitución.

La suite final 2PC pasó 37 comprobaciones. Validó el inicio de sesión de editores y usuarios de consulta, la reversión tras indisponibilidad del campus y las recuperaciones a partir de caídas antes y después de registrar una decisión. La pérdida simulada de respuesta se resolvió con el comprobante central sin modificar COMMIT. La auditoría terminó sin transacciones pendientes.

### Segunda iteración

La recuperación de San Carlos alcanzó el objetivo con el servidor original detenido y conservó el SHA-256 del volumen original durante el aislamiento. Tras simular una transferencia parcial, el operador reanudó la sustitución desde el diario y la instancia arrancó con la barrera HBA activa. Se reconstruyeron las réplicas, se comprobó la presencia de A y la ausencia de B en los seis nodos, y San Carlos archivó WAL en la timeline 4.

La auditoría bloqueó tanto un central como un campus recuperados a un instante anterior a un COMMIT 2PC por faltar sus comprobantes. Las verificaciones de concurrencia rechazaron diarios no autorizados y una preparación tardía después de ROLLBACK. Se conservaron las decisiones históricas.

Las comprobaciones de barrera y concurrencia cerraron sesiones ordinarias, rechazaron conexiones nuevas, mantuvieron la protección tras terminar el coordinador y restauraron el acceso del editor después de validar. Las regresiones reportaron 25 comprobaciones de respaldos, 37 de 2PC, 13 de PITR aislado y 22 de integración. Dentro de la integración, las suites de Gabo pasaron 93 comprobaciones en modo completo y 33 en modo rápido. [Evidencias y comandos](04_transacciones_respaldos.md#evidencias-de-la-segunda-iteración).

La ejecución de las pruebas PyQGIS sin interfaz y la comprobación visual del complemento quedan pendientes en un equipo con QGIS. Los resultados históricos de Samuel se detallan en su módulo. [Pruebas del complemento](03_plugin_y_estilos.md#6-pruebas).

La demostración prevista presenta la arquitectura, un inicio de sesión y una edición por QGIS, la propagación del cambio, los respaldos verificados, el objetivo PITR y una transacción recuperada. El guion distribuye estas acciones en diez minutos. [Guion de demostración](06_guion_video.md).

## 8. Limitaciones y conclusiones

Las copias lógicas y físicas por nodo tienen puntos propios de consistencia. Un PITR de un campus puede revertir su historia sin revertir la de los otros propietarios. Cuando la evidencia del original resulta insuficiente, la copia puede quedar aislada hasta conciliar las credenciales, las decisiones 2PC y el máximo de los IDs. El 2PC depende de su registro durable, de la disponibilidad de cada participante y de la conservación de sus comprobantes. Una transacción preparada puede mantener bloqueos hasta que se resuelva.

SIG-TEC permite consultar datos de todo el TEC desde cada sede y mantiene el control de escritura en el campus propietario. La recuperación combina WAL para la historia de un nodo y replicación lógica para volver a construir las copias de consulta. El caso de usuarios exige una garantía distinta y usa una decisión durable para coordinar el central y el rol del campus.

## 9. Referencias

- Documentación de módulos y aportes. [Samuel, arquitectura](01_arquitectura.md) · [Gabo, replicación](02_replicacion_vistas.md) · [Samuel, complemento](03_plugin_y_estilos.md) · [Justin, recuperación](04_transacciones_respaldos.md).
- Manual de PostgreSQL 16. [Replicación lógica](https://www.postgresql.org/docs/16/logical-replication.html) · [Archivado continuo y PITR](https://www.postgresql.org/docs/16/continuous-archiving.html) · [PREPARE TRANSACTION](https://www.postgresql.org/docs/16/sql-prepare-transaction.html).
- Documentación de los proyectos. [Manual de PostGIS 3.4](https://postgis.net/docs/manual-3.4/) · [Documentación de QGIS](https://docs.qgis.org/).
