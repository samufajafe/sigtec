BEGIN;
CREATE SCHEMA IF NOT EXISTS transacciones;
REVOKE ALL ON SCHEMA transacciones FROM PUBLIC;

CREATE TABLE IF NOT EXISTS transacciones.comprobante (
    gid text PRIMARY KEY,
    usuario text NOT NULL,
    creado_en timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- Barrera durable contra un PREPARE retrasado tras perder la conexión.
CREATE TABLE IF NOT EXISTS transacciones.cancelacion (
    gid text PRIMARY KEY,
    creado_en timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE IF NOT EXISTS transacciones.instalacion (
    unica boolean PRIMARY KEY DEFAULT true CHECK (unica),
    despliegue text NOT NULL,
    directorio text NOT NULL
);
REVOKE ALL ON ALL TABLES IN SCHEMA transacciones FROM PUBLIC;
COMMIT;
