#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/comun_respaldos.sh"
[[ $# == 0 ]] || error 'Uso: probar_2pc.sh'
laboratorio
rec="$RAIZ/scripts/recuperar_2pc.sh"
crear="$RAIZ/scripts/crear_usuario.sh"
id=$(ident_prueba)
# Credencial sintética de la prueba. La interfaz --stdin conserva comillas y barras.
clave=$'Prueba\'"\\$! 2PC á'
nombre=$'Prueba O\'Connor / "Edición"\nSIG-TEC'
caido=0
reponer() {
  if (( caido )); then docker start pg-sancarlos >/dev/null; fi
}
trap reponer EXIT
tx() {
  local u=$1 modo=${2:-}
  printf '%s' "$clave" |
    SIGTEC_2PC_FALLO=$modo bash "$crear" "$u" --stdin sancarlos consulta "$nombre"
}
usuario() { sql central "SELECT count(*) FROM auth.usuario WHERE username='$1' AND activo AND rol='consulta'"; }
rol() { sql sancarlos "SELECT count(*) FROM pg_roles WHERE rolname='$1' AND rolcanlogin AND pg_has_role(oid,'sigtec_lectura','MEMBER')"; }
preparada() { sql "$1" "SELECT count(*) FROM pg_prepared_xacts WHERE gid='sigtec:$2:$1'"; }
id_de() { awk '/^Transacci/ {print $2; exit}' <<<"$1"; }
decidida() {
  local salida
  salida=$(bash "$rec" estado "$1") || return 1
  grep -Fq "\"decision\": \"$2\"" <<<"$salida"
}
# psql no interpola variables con -c SQL. La prueba de autenticación utiliza
# un script por stdin en Docker y un secreto separado en el entorno local.
validar_login() {
  local u=$1 auth login hex
  hex=$(printf '%s' "$clave" | od -An -v -tx1 | tr -d ' \n')
  auth=$(docker exec -i pg-central bash -ceu '
     export PGPASSWORD="$SIGTEC_LOGIN_PASSWORD"
     exec psql -XAtqw -v ON_ERROR_STOP=1 -h 127.0.0.1 -U sigtec_login -d "$POSTGRES_DB"
  ' <<SQL
SELECT campus_codigo FROM auth.fn_login('$u',convert_from(decode('$hex','hex'),'UTF8'));
SQL
) || return 1
  login=$(printf '%s' "$clave" | docker exec -i pg-sancarlos bash -ceu '
     export PGPASSWORD
     PGPASSWORD=$(cat)
     exec psql -XAtqw -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$1" -d "$POSTGRES_DB" -c "SELECT current_user"
  ' -- "$u") || return 1
  [[ $auth == sancarlos && $login == "$u" ]]
}
final() {
  local u=$1 valor=$2 idtx=$3
  [[ $(usuario "$u") == "$valor" && $(rol "$u") == "$valor" &&
     $(preparada central "$idtx") == 0 && $(preparada sancarlos "$idtx") == 0 ]]
}
abrupta() {
  local modo=$1 u=$2 ret=0
  salida=$(tx "$u" "$modo") || ret=$?
  printf '%s\n' "$salida"
  idtx=$(id_de "$salida")
  [[ $ret == 75 && $idtx =~ ^[a-f0-9]{32}$ ]]
}
reiniciar() {
  docker start pg-sancarlos >/dev/null || return 1
  local limite=$((SECONDS + 90))
  until [[ $(docker inspect -f '{{.State.Health.Status}}' pg-sancarlos) == healthy ]]; do
    (( SECONDS < limite )) || return 1
    sleep 1
  done
  caido=0
}
bash "$rec" inicializar
u="prueba_a_$id"
salida=$(tx "$u"); printf '%s\n' "$salida"; idtx=$(id_de "$salida")
prueba 'A: confirma usuario y rol, sin preparados' final "$u" 1 "$idtx"
prueba 'A: autenticación por SCRAM y conexión al campus con caracteres especiales' validar_login "$u"
prueba 'I: usuario duplicado rechazado' rechaza tx "$u"
prueba 'I: campus inválido' rechaza bash "$crear" "prueba_i_$id" X noexiste consulta Prueba
prueba 'I: rol inválido' rechaza bash "$crear" "prueba_i_$id" X sancarlos superuser Prueba
prueba 'I: contraseña vacía' rechaza bash "$crear" "prueba_i_$id" "" sancarlos consulta Prueba
prueba 'I: 73 bytes rechazados por límite bcrypt' rechaza bash "$crear" "prueba_i_$id" "$(printf '%073d' 0)" sancarlos consulta Prueba
prueba 'I: nombre de rol que intenta introducir SQL' rechaza bash "$crear" "';drop table" X sancarlos consulta Prueba
prueba 'I: nombre completo con comilla, Unicode y salto de línea preservado' iguales \
  "$(sql central "SELECT encode(convert_to(nombre_completo,'UTF8'),'hex') FROM auth.usuario WHERE username='$u'")" \
  "$(printf '%s' "$nombre" | od -An -v -tx1 | tr -d ' \n')"

u="prueba_editor_$id"
salida=$(printf '%s' "$clave" | bash "$crear" "$u" --stdin sancarlos editor "$nombre")
printf '%s\n' "$salida"
prueba 'A: editor registrado y miembro de sigtec_editor en el campus' iguales \
  "$(sql central "SELECT count(*) FROM auth.usuario WHERE username='$u' AND rol='editor'")|$(sql sancarlos "SELECT pg_has_role('$u','sigtec_editor','MEMBER')")" \
  '1|t'
prueba 'A: editor se autentica y conecta al campus' validar_login "$u"

u="prueba_b_$id"
if salida=$(tx "$u" fallo-segundo 2>&1); then fail 'B: segunda preparación debió fallar'; fi
printf '%s\n' "$salida"; idtx=$(id_de "$salida")
prueba 'B: central preparado antes del fallo del segundo' grep -Fxq 'central PREPARED' <<<"$salida"
prueba 'B: rollback durable y ausencia de efectos' decidida "$idtx" ROLLBACK
prueba 'B: ambos participantes quedaron limpios' final "$u" 0 "$idtx"

u="prueba_c_$id"
docker stop -t 30 pg-sancarlos >/dev/null
caido=1
if salida=$(tx "$u" 2>&1); then fail 'C: la operación con campus apagado debió fallar'; fi
printf '%s\n' "$salida"; idtx=$(id_de "$salida")
prueba 'C: central no confirmado con campus apagado' iguales "$(usuario "$u")" 0
prueba 'C: se conservó la decisión ROLLBACK pendiente' grep -Fq "\"id\": \"$idtx\"" < <(bash "$rec" pendientes)
reiniciar || error 'No regresó el campus de prueba'
bash "$rec" resolver "$idtx"
prueba 'C: campus recuperado y rollback completo' final "$u" 0 "$idtx"

u="prueba_d_$id"
prueba 'D: caída abrupta antes de decidir' abrupta antes-decision "$u"
prueba 'D: dos participantes quedaron preparados' iguales "$(preparada central "$idtx")|$(preparada sancarlos "$idtx")" '1|1'
bash "$rec" resolver "$idtx"
prueba 'D: recuperación tomó ROLLBACK' decidida "$idtx" ROLLBACK
prueba 'D: ambos quedaron limpios' final "$u" 0 "$idtx"

for modo in tras-decision tras-primer-commit perder-respuesta; do
  case $modo in
    tras-decision) caso=E; esperado=1;;
    tras-primer-commit) caso=F; esperado=0;;
    perder-respuesta) caso=G; esperado=0;;
  esac
  u="prueba_${caso,,}_$id"
  prueba "$caso: caída abrupta $modo" abrupta "$modo" "$u"
  prueba "$caso: COMMIT durable antes de recuperar" decidida "$idtx" COMMIT
  prueba "$caso: preparados según punto de caída" iguales "$(preparada central "$idtx")|$(preparada sancarlos "$idtx")" "$esperado|1"
  bash "$rec" estado "$idtx"
  bash "$rec" resolver "$idtx"
  prueba "$caso: recuperación mantuvo COMMIT y verificó efectos" final "$u" 1 "$idtx"
done
bash "$rec" resolver todos
prueba 'H: recuperación repetida sin cambiar decisiones ni duplicar' bash "$rec" resolver todos
prueba 'H: auditoría de comprobantes y preparados en los seis nodos' bash "$rec" auditar
gid="prueba-desconocida-$id"
pg sancarlos <<SQL
BEGIN;
SELECT 1;
PREPARE TRANSACTION '$gid';
SQL
prueba 'GID sin decisión detectado y conservado' rechaza bash "$rec" resolver todos
prueba 'GID desconocido no fue resuelto automáticamente' iguales "$(sql sancarlos "SELECT count(*) FROM pg_prepared_xacts WHERE gid='$gid'")" 1
sql sancarlos "ROLLBACK PREPARED '$gid'"
resultado
