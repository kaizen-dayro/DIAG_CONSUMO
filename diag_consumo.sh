#!/usr/bin/env bash
# =============================================================================
#  diag_consumo.sh  -  Diagnostico en tiempo real de consumo: Linux + Oracle
#  Version 2.0  (2026-11)
# =============================================================================
#  PARA QUE SIRVE
#   En ~20 segundos entrega UN PANEL de una sola pantalla que responde, con
#   evidencia, las 5 preguntas de una sesion critica por consumo alto:
#     1. Esta saturado?                  (CPU, memoria, disco, BD, conexiones, espacio)
#     2. Quien consume?                  (la BD, ASM, Grid, agentes, otro)
#     3. En que gasta el tiempo la BD?   (CPU, I/O, bloqueos, concurrencia...)
#     4. Que SQL / aplicacion?           (cruce PID del SO -> SID -> SQL_ID)
#     5. Que hacer?                      (acciones en orden, con responsable y
#                                         el comando para VERIFICAR cada una)
#   El detalle tecnico completo (evidencia por seccion, cruce SO<->BD, historia,
#   notas didacticas) NO se pierde: queda en el reporte guardado y se ve en
#   pantalla con -d.
#
#  COMO TRABAJA
#   - Mide el SO leyendo /proc durante N segundos (no requiere mpstat/iostat).
#   - AL MISMO TIEMPO muestrea cada BD: V$SESSION cada segundo y deltas de
#     V$SQLSTATS, V$SYSSTAT, V$SYS_TIME_MODEL (no requieren packs).
#   - Si CONTROL_MANAGEMENT_PACK_ACCESS incluye DIAGNOSTIC (y no se usa -n),
#     agrega historia de V$ACTIVE_SESSION_HISTORY.
#   - Cruza SO y BD, valida que ambos cuenten la misma historia (verificacion
#     cruzada) y arma el diagnostico y las acciones.
#
#  GARANTIAS PARA PRODUCCION (SOLO DIAGNOSTICA)
#   - Solo SELECT sobre vistas V$ / DBA_ y lectura de /proc. No hay ALTER,
#     KILL, DDL, DML ni cambios de parametros. Lo unico que marca es el
#     MODULE de su propia sesion ('DIAG_CONSUMO') para que se identifique.
#   - Las acciones y comandos que muestra NO se ejecutan: son solo referencia.
#   - Cada consulta a la BD tiene tiempo maximo: si la BD no responde, el
#     script lo reporta como hallazgo y continua con el SO.
#   - Archivos: temporales en /tmp (se borran al salir) + el reporte de texto
#     + pasos_<BD>_<host>_<fecha>.sql: consultas de seguimiento (SOLO SELECT).
#     Los KILL SESSION alli son TEXTO de referencia: se usan solo a mano y con
#     autorizacion del cliente.
#
#  USO (el DBA indica la instancia con ORACLE_SID, como para sqlplus)
#   export ORACLE_SID=rrhh
#   ./diag_consumo.sh                  PANEL de una pantalla (10 s de medicion)
#   ./diag_consumo.sh -d               panel + DETALLE tecnico completo en pantalla
#   ./diag_consumo.sh -s sinergy       otra instancia sin cambiar ORACLE_SID
#   ./diag_consumo.sh --todas          todas las BD del servidor a la vez
#   ./diag_consumo.sh -i 30 -m 30      30 s de medicion, 30 min de historia ASH
#   ./diag_consumo.sh -n               sin ASH (BD sin Diagnostics Pack)
#   ./diag_consumo.sh -l 5             querys "largas" desde 5 min (def. 10)
#   ./diag_consumo.sh --inactivas 60   sesiones INACTIVE de mas de 60 min (def. 30)
#   ./diag_consumo.sh -q               detalle sin notas didacticas (modo experto)
#   ./diag_consumo.sh --solo-so        solo sistema operativo
#   ./diag_consumo.sh --ascii          sin caracteres graficos (terminal sin UTF-8)
#   ./diag_consumo.sh --glosario       guia: como leer el panel, SO y eventos Oracle
#   ./diag_consumo.sh -o DIR           carpeta del reporte (def. /tmp/diag_consumo)
#   ./diag_consumo.sh --no-guardar     no guardar el reporte
#
#  EJECUTAR COMO: oracle (dueno del ORACLE_HOME), con ./diag_consumo.sh o bash
#  diag_consumo.sh ("sh diag_consumo.sh" tambien sirve: se relanza con bash).
#  Como root tambien funciona: la parte de BD se ejecuta con 'su' al dueno del
#  proceso pmon. Conexion por defecto "/ as sysdba". Usuario de monitoreo (sin
#  @servicio): DIAG_CONNECT="usr/clave" ./diag_consumo.sh
#  Requiere SELECT_CATALOG_ROLE (y EXECUTE sobre DBMS_LOCK si la BD es < 18c).
# =============================================================================

# Si lo ejecutan con "sh" (bash en modo POSIX o dash) se relanza con bash:
# el modo POSIX no acepta la sintaxis "< <(...)" que usa el script.
if [ -z "${BASH_VERSION:-}" ] || case ":${SHELLOPTS:-}:" in *:posix:*) true ;; *) false ;; esac; then
  if [ -z "${DIAG_REEXEC:-}" ] && [ -x /bin/bash ]; then export DIAG_REEXEC=1; exec /bin/bash "$0" "$@"; fi
  echo "diag_consumo.sh requiere bash. Ejecute:  ./diag_consumo.sh   o   bash diag_consumo.sh"; exit 1
fi

# Terminal UTF-8? (se revisa ANTES de fijar LC_ALL=C). Si no, o con --ascii / DIAG_ASCII=1, se dibuja en ASCII.
DIAG_UTF=0
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) DIAG_UTF=1 ;; esac
[ -n "${DIAG_ASCII:-}" ] && DIAG_UTF=0

export LC_ALL=C
umask 022

DIAG_VERSION="2.0"
INTERVAL=10            # segundos de medicion (SO y BD al mismo tiempo)
ASH_MIN=15             # minutos de historia ASH
OUTDIR="/tmp/diag_consumo"
SAVE=1
QUIET=0
NO_ASH=0
SOLO_SO=0
ONLY_SID=""
ALL_DB=0
SID_SRC=""
CONNECT="${DIAG_CONNECT:-/ as sysdba}"
SQL_EXTRA=${DIAG_SQL_EXTRA:-45}   # segundos extra antes de declarar "la BD no responde"
LONG_MIN=10            # minutos: una query que lleva mas que esto se reporta como "larga"
INACT_MIN=30           # minutos: sesiones INACTIVE por mas de esto se detallan
DETAIL=0               # -d: mostrar tambien el detalle tecnico en pantalla
PANEL_MAX_ACT=4        # acciones que muestra el panel (todas quedan en el detalle)

# ------------------------- UMBRALES (ajustables) -----------------------------
CPU_WARN=70;    CPU_CRIT=90      # % CPU usada (usuario + sistema)
RUNQ_WARN=1.0;  RUNQ_CRIT=2.0    # procesos en cola de CPU por cada CPU
IOW_WARN=10;    IOW_CRIT=25      # % iowait
STEAL_WARN=5;   STEAL_CRIT=15    # % steal (VM / OCI / VMware)
MEM_WARN=20;    MEM_CRIT=10      # % MemAvailable (menor es peor)
SWAP_WARN=10;   SWAP_CRIT=500    # paginas/s de swap (entrada + salida)
AWAIT_WARN=10;  AWAIT_CRIT=25    # ms de latencia de disco
FS_WARN=80;     FS_CRIT=90       # % uso de filesystem
AAS_WARN=0.7;   AAS_CRIT=1.0     # sesiones activas promedio / CPU_COUNT
LOGON_WARN=5                     # conexiones nuevas por segundo
HPARSE_WARN=100                  # hard parses por segundo
READS_HI=1000                    # bloques/s de disco por sesion = "lecturas elevadas"
PROC_WARN=80;   PROC_CRIT=90     # % de PROCESSES: desde 80 se detallan sesiones por usuario y aplicacion
PSI_CPU_WARN=40; PSI_IO_WARN=25; PSI_MEM_WARN=10   # % del tiempo con procesos frenados (PSI, kernel >= 4.20)

declare -A OS DKV DB_OH DB_OWNER DB_PMON DB_RC1
declare -a DB_SIDS F_SEV F_TXT NEXT_STEPS CAUSE_S CAUSE_T ACT_S ACT_T ACT_O ACT_E ACT_C VACT VCAUSE PANEL_ALSO
TIMEOUT_BIN=$(command -v timeout 2>/dev/null)
NCPU=1; SECS=1; HZ=100; UPTIME=0; RUN_HOST=""; RUN_TS=""; PANEL_HEAD=""; CONF_TXT=""; VOVERALL=0; VSHARE=0

# =============================================================================
#  UTILIDADES DE PRESENTACION
# =============================================================================
rep() { local s="" i; for ((i = 0; i < ${2:-0}; i++)); do s+=$1; done; printf '%s' "$s"; }

setup_colors() {
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    cR=$'\033[1;31m'; cY=$'\033[1;33m'; cG=$'\033[1;32m'; cC=$'\033[0;36m'; cB=$'\033[1m'; cN=$'\033[0m'
    cU=$'\033[1;34m'; cM=$'\033[1;35m'
  else
    cR=""; cY=""; cG=""; cC=""; cB=""; cN=""; cU=""; cM=""
  fi
  if [ "$DIAG_UTF" = 1 ]; then
    G_FULL='█'; G_EMPTY='░'; G_SPARK='▁ ▂ ▃ ▄ ▅ ▆ ▇ █'; G_HR='═'; G_DOT='●'; G_SEP='·'; G_ARR='→'; G_OVER='▶'
  else
    G_FULL='#'; G_EMPTY='.'; G_SPARK='_ . : - = + * #'; G_HR='='; G_DOT='*'; G_SEP='|'; G_ARR='->'; G_OVER='>'
  fi
  LINE=$(rep "$G_HR" 112)
}

sevtag() {
  case "$1" in
    3) printf '%s%-10s%s' "$cR" "[CRITICO]" "$cN" ;;
    2) printf '%s%-10s%s' "$cY" "[ATENCION]" "$cN" ;;
    0) printf '%s%-10s%s' "$cG" "[OK]" "$cN" ;;
    *) printf '%s%-10s%s' "$cC" "[INFO]" "$cN" ;;
  esac
}
section() {  # titulo [severidad]
  echo; echo "$LINE"
  if [ -n "$2" ]; then printf ' %s%-92s%s %s\n' "$cB" "$1" "$cN" "$(sevtag "$2")"
  else printf ' %s%s%s\n' "$cB" "$1" "$cN"; fi
  echo "$LINE"
}
subsec() { echo; printf ' %s> %s%s\n' "$cB" "$1" "$cN"; }
tip() { [ "$QUIET" = 1 ] && return 0; local l; for l in "$@"; do printf '   %s(i) %s%s\n' "$cC" "$l" "$cN"; done; }
progress() { printf '%s\n' "$*" >&3 2>/dev/null; }
# Imprime un texto largo cortado por palabras (~110 columnas) con sangria colgante.
# wrapp "prefijo 1ra linea" "prefijo siguientes" "texto"   (ignora codigos de color al medir)
wrapp() {
  P1="$1" PN="$2" T="$3" W="${WRAPW:-110}" awk 'BEGIN{
    p1=ENVIRON["P1"]; pn=ENVIRON["PN"]; t=ENVIRON["T"]; w=ENVIRON["W"]+0
    n=split(t, a, " "); line=p1; ll=vl(p1); first=1
    for (i=1; i<=n; i++) { x=a[i]; lx=vl(x)
      if (!first && ll+1+lx > w) { print line; line=pn x; ll=vl(pn)+lx }
      else { line=line (first ? "" : " ") x; ll+=(first ? 0 : 1)+lx }
      first=0 }
    print line }
    function vl(s,  c) { c=s; gsub(/\033\[[0-9;]*m/,"",c); return length(c) }'
}

fge()  { awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{exit !((a+0)>=(b+0))}'; }
flt()  { awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{exit !((a+0)<(b+0))}'; }
div()  { awk -v a="${1:-0}" -v b="${2:-0}" -v d="${3:-1}" 'BEGIN{ if (b+0==0) v=0; else v=(a+0)/(b+0); printf "%." d "f", v }'; }
pctof(){ awk -v a="${1:-0}" -v b="${2:-0}" -v d="${3:-0}" 'BEGIN{ if (b+0==0) v=0; else v=(a+0)*100/(b+0); printf "%." d "f", v }'; }
sev_hi() { if fge "$1" "$3"; then echo 3; elif fge "$1" "$2"; then echo 2; else echo 0; fi; }
sev_lo() { if flt "$1" "$3"; then echo 3; elif flt "$1" "$2"; then echo 2; else echo 0; fi; }
maxsev() { local m=0 s; for s in "$@"; do [ "${s:-0}" -gt "$m" ] 2>/dev/null && m=$s; done; echo "$m"; }
hcnt() { awk -v x="${1:-0}" 'BEGIN{x+=0; if(x>=1e9)printf "%.1fG",x/1e9; else if(x>=1e6)printf "%.1fM",x/1e6; else if(x>=1e4)printf "%.1fK",x/1e3; else printf "%.0f",x}'; }
hnum2() { awk -v x="${1:-0}" 'BEGIN{x+=0; if(x>=1e9)printf "%.2fG",x/1e9; else if(x>=1e6)printf "%.2fM",x/1e6; else if(x>=1e4)printf "%.1fK",x/1e3; else printf "%.0f",x}'; }
hnum() { awk -v x="${1:-0}" 'BEGIN{x+=0; if(x>=1e9)printf "%.1fG",x/1e9; else if(x>=1e6)printf "%.1fM",x/1e6; else if(x>=1e4)printf "%.1fK",x/1e3; else if(x>=100)printf "%.0f",x; else printf "%.1f",x}'; }
hdur() { awk -v s="${1:-0}" 'BEGIN{s=int(s+0); d=int(s/86400); h=int((s%86400)/3600); m=int((s%3600)/60); x=s%60; if(d>0)printf "%dd%02dh",d,h; else if(h>0)printf "%dh%02dm",h,m; else if(m>0)printf "%dm%02ds",m,x; else printf "%ds",x}'; }
first_sentence() { local s=${1%%. [A-Z]*}; [ "$s" != "$1" ] && s="$s."; printf '%s' "$s"; }

# ---- graficos de texto
# barra simple (detalle): porcentaje ancho
bar() { local w=${2:-40} n
  n=$(awk -v p="${1:-0}" -v w="$w" 'BEGIN{p+=0; if(p<0)p=0; if(p>100)p=100; print int(p*w/100+0.5)}')
  printf '%s%s' "$(rep "$G_FULL" "$n")" "$(rep "$G_EMPTY" $((w - n)))"; }
# barra del panel: porcentaje ancho severidad (color segun severidad; marca si pasa de 100%)
gbar() { local w=${2:-26} n col over=" "
  n=$(awk -v p="${1:-0}" -v w="$w" 'BEGIN{p+=0; if(p<0)p=0; n=int(p*w/100+0.5); if(p>0 && n==0)n=1; if(n>w)n=w; print n}')
  case "${3:-0}" in 3) col=$cR ;; 2) col=$cY ;; 1) col=$cC ;; *) col=$cG ;; esac
  fge "${1:-0}" 100.5 && over=$G_OVER
  printf '%s%s%s%s%s%s%s' "$col" "$(rep "$G_FULL" "$n")" "$cN" "$(rep "$G_EMPTY" $((w - n)))" "$col" "$over" "$cN"; }
# minigrafico de tendencia: "v1 v2 ..." maximo(0=auto) ancho_maximo
spark() {
  awk -v vals="$1" -v mx="${2:-0}" -v W="${3:-40}" -v g="$G_SPARK" 'BEGIN{
    n=split(vals,a," "); ng=split(g,ch," "); if (n==0) exit
    if (n>W) { gs=int((n+W-1)/W); m=0
      for (i=1;i<=n;i+=gs) { s=0; c=0; for (j=i;j<i+gs && j<=n;j++) { s+=a[j]; c++ } b[++m]=s/c }
      n=m; for (i=1;i<=n;i++) a[i]=b[i] }
    if (mx+0<=0) for (i=1;i<=n;i++) if (a[i]+0>mx) mx=a[i]+0
    if (mx<=0) mx=1
    for (i=1;i<=n;i++) { k=int(a[i]/mx*(ng-1)+0.5)+1; if (k>ng) k=ng; if (k<1) k=1; printf "%s", ch[k] } }'
}
ptitle() { echo; printf ' %s%s%s  %s%s%s\n' "$cB" "$1" "$cN" "$cC" "$2" "$cN"; }
prow() {  # etiqueta porcentaje severidad valor detalle
  printf '  %-19.19s %s %s%8s%s  %s %s\n' "$1" "$(gbar "$2" 26 "$3")" "$cB" "$4" "$cN" "$(sevtag "$3")" "$5"; }

add_find() { F_SEV+=("$1"); F_TXT+=("$2"); }                # severidad texto
addc() { CAUSE_S+=("$1"); CAUSE_T+=("$2"); }                # severidad causa
add_action() {  # severidad accion responsable esfuerzo [comando para verificar]  (sin repetir la misma accion)
  local x; for x in "${ACT_T[@]}"; do [ "$x" = "$2" ] && return 0; done
  ACT_S+=("$1"); ACT_T+=("$2"); ACT_O+=("$3"); ACT_E+=("$4"); ACT_C+=("${5:-}"); }
add_next() { local x; for x in "${NEXT_STEPS[@]}"; do [ "$x" = "$1" ] && return 0; done; NEXT_STEPS+=("$1"); }
dk() { printf '%s' "${DKV[$1|$2]}"; }                   # sid clave

# Funciones awk compartidas (POSIX: funcionan con gawk y mawk)
AWKLIB='
function hn(x) { x+=0; if (x>=1e9) return sprintf("%.1fG",x/1e9); if (x>=1e6) return sprintf("%.1fM",x/1e6); if (x>=1e4) return sprintf("%.1fK",x/1e3); if (x>=100) return sprintf("%.0f",x); return sprintf("%.1f",x) }
function hdur(s,  d,h,m,x) { s=int(s+0); d=int(s/86400); h=int((s%86400)/3600); m=int((s%3600)/60); x=s%60; if (d>0) return sprintf("%dd%02dh",d,h); if (h>0) return sprintf("%dh%02dm",h,m); if (m>0) return sprintf("%dm%02ds",m,x); return sprintf("%ds",x) }
function hc(x) { x+=0; if (x<1e4) return sprintf("%.0f",x); return hn(x) }
function cut(s,n) { return (length(s)>n) ? substr(s,1,n-1) "~" : s }
function norm(m,  n,p,i,r) {
  if (m=="" || m=="-") return "-"
  if (H!="" && (tolower(m)==tolower(H) || index(tolower(m), tolower(H) ".")==1)) return "(BD: procesos internos)"
  n=split(m,p,"-")
  if (n>=3 && length(p[n])==5 && length(p[n-1])>=6 && length(p[n-1])<=10 && p[n] ~ /^[a-z0-9]+$/ && p[n-1] ~ /^[a-z0-9]+$/) {
    r=p[1]; for (i=2;i<=n-2;i++) r=r "-" p[i]; return r
  }
  return m
}
function classify(user, a, comm,   s) {
  if (a=="" && comm ~ /^(oracle_[0-9]+_|ora_|asm_|apx_)/) a=comm
  if (a=="" || a ~ /^\[/) { if (comm ~ /^kswapd/) return "KSWAPD:"; return "KERNEL:" }
  if (a ~ /^ora_[a-z0-9]+_./) { s=a; sub(/^ora_[a-z0-9]+_/,"",s); sub(/ .*$/,"",s); return "DBBG:" s }
  if (a ~ /^(asm|apx)_[a-z0-9]+_/ || a ~ /^oracle\+(ASM|APX)/) return "ASM:"
  if (a ~ /^mdb_[a-z0-9]+_/ || a ~ /^oracle-MGMTDB/) return "GIMR:"
  if (a ~ /^oracle_[0-9]+_./) { s=a; sub(/^oracle_[0-9]+_/,"",s); sub(/ .*$/,"",s); return "DBFG:" s }
  if (a ~ /^oracle[^ \/]+ \(/) { s=a; sub(/^oracle/,"",s); sub(/ .*$/,"",s); return "DBFG:" s }
  if (a ~ /tnslsnr/) return "LISTENER:"
  if (a ~ /(ocssd|cssdagent|cssdmonitor|crsd|evmd|ohasd|gipcd|octssd|oraagent|orarootagent|scriptagent|mdnsd|gpnpd|osysmond|ologgerd|evmlogger|diskmon|appagent)/) return "GRID:"
  if (a ~ /(OSWatcher|oswbb|ExaWatcher|tfactl|ahf|oswsub)/) return "MONITOR:"
  if (comm ~ /^(pidstat|iostat|mpstat|vmstat|sar|sadc|nmon|netstat)$/) return "MONITOR:"
  if (a ~ /diag_consumo/) return "SELF:"
  if (a ~ /(^|\/)(rman|expdp|impdp|exp|imp|sqlplus|sqlldr|dgmgrl|srvctl|crsctl|asmcmd|dbcli|dbaascli|datapatch|opatch)( |$)/) return "ORATOOL:"
  if (a ~ /java/) return "JAVA:"
  if (a ~ /(^|\/)(gzip|gunzip|bzip2|xz|pigz|zstd|tar|cp|mv|rsync|scp|sftp|dd|find|zip|unzip|cpio|md5sum|sha1sum|sha256sum|du)( |$)/) return "COPIA:"
  return "OTRO:"
}
function catlabel(cat, sid, user, comm,   c) {
  if (cat=="DBFG") return "BD " sid ": sesiones de usuario"
  if (cat=="DBBG") return "BD " sid ": procesos internos (background)"
  if (cat=="ASM") return "ASM (almacenamiento Oracle)"
  if (cat=="GIMR") return "GIMR (-MGMTDB)"
  if (cat=="GRID") return "Clusterware (Grid Infrastructure)"
  if (cat=="LISTENER") return "Listener"
  if (cat=="MONITOR") return "Monitoreo (OSWatcher/AHF/sysstat)"
  if (cat=="SELF") return "Este diagnostico"
  if (cat=="ORATOOL") return "Herramienta Oracle: " comm
  if (cat=="JAVA") return "Java (usuario " user ")"
  if (cat=="COPIA") return "Copia/compresion: " comm
  if (cat=="KSWAPD") return "Kernel: kswapd (liberando memoria)"
  if (cat=="KERNEL") { c=comm; sub(/[\/:].*$/,"",c); sub(/[0-9]+$/,"",c); return "Kernel: " c }
  return "Otro: " comm " (" user ")"
}
'

# =============================================================================
#  DICCIONARIO DIDACTICO (eventos y clases de espera)
# =============================================================================
explain_event() {
  case "$1" in
    "ON CPU") echo "En CPU (o en la cola del SO esperando CPU). Mucho = SQL con muchas lecturas logicas, PL/SQL pesado o parsing." ;;
    "db file sequential read") echo "Lee 1 bloque de disco (tipico: acceso por indice). Mucho = el SQL lee demasiados bloques, o el disco esta lento." ;;
    "db file scattered read") echo "Lectura multibloque a memoria (full scan). Revisar si el full scan es necesario o falta un indice." ;;
    "db file parallel read") echo "Lectura en lote de bloques dispersos (prefetch por indice). Mucho I/O por indice." ;;
    "direct path read") echo "Full scan grande leido directo a la PGA: tablas grandes recorridas completas (o paralelo)." ;;
    "direct path read temp"|"direct path write temp") echo "Ordenamiento / hash join que no cabe en la PGA y usa TEMP en disco." ;;
    "direct path write") echo "Escritura directa: cargas masivas, CTAS, INSERT /*+APPEND*/, LOBs." ;;
    "read by other session") echo "Otra sesion ya esta leyendo ESE MISMO bloque de disco y esta espera. Varias sesiones con el mismo SQL." ;;
    "log file sync") echo "COMMIT esperando que LGWR escriba el redo. Demasiados commits o disco de redo lento." ;;
    "log file parallel write") echo "LGWR escribiendo redo en disco. Si es lento, revisar latencia del disco de redo." ;;
    "log file switch (archiving needed)") echo "No puede reutilizar el redo porque el archivado no termina (FRA llena?). La BD se DETIENE." ;;
    "log file switch"*) echo "Cambio de redo log demorado (redo logs pequenos o checkpoint lento)." ;;
    "enq: TX - row lock contention") echo "BLOQUEO DE FILA: otra sesion modifico la fila y no ha hecho COMMIT. Ver BLOQUEOS." ;;
    "enq: TM - contention") echo "Bloqueo de tabla. Causa tipica: llave foranea (FK) sin indice al borrar/actualizar la tabla padre." ;;
    "enq: TX - index contention") echo "Inserciones concurrentes en el mismo bloque de indice (llaves generadas por secuencia)." ;;
    "enq: TX - allocate ITL entry") echo "Bloque sin espacio para mas transacciones concurrentes (INITRANS bajo)." ;;
    "enq: HW - contention") echo "Competencia por extender un segmento (inserciones masivas concurrentes)." ;;
    "enq: SQ - contention") echo "Secuencia con CACHE bajo usada por muchas sesiones." ;;
    "enq: KO - fast object checkpoint") echo "Checkpoint de un objeto antes de leerlo con direct path read." ;;
    "enq: CF - contention") echo "Contencion en el controlfile (muchos cambios de log / backups)." ;;
    "enq: "*) echo "Espera por un candado (enqueue): TX=fila, TM=tabla, SQ=secuencia, HW=espacio, US=undo." ;;
    "cursor: pin S") echo "Muchas sesiones ejecutando el MISMO SQL a la vez (mutex). Gira en CPU antes de dormir: sube el CPU del SO." ;;
    "cursor: pin S wait on X") echo "Esperan a que otra sesion termine el HARD PARSE del mismo SQL (invalidacion, estadisticas, binds)." ;;
    "cursor: mutex X"|"cursor: mutex S") echo "Contencion en el cursor padre: muchas versiones hijas (version count) o parsing concurrente." ;;
    "library cache lock"|"library cache pin") echo "Un objeto (paquete/tabla) se compila o altera mientras otros lo usan (DDL, GRANT, recompilacion)." ;;
    "library cache: mutex X"|"library cache: mutex S") echo "Concurrencia alta en library cache: hard parse excesivo u objeto muy usado." ;;
    "latch: shared pool") echo "Presion en shared pool por hard parse (SQL sin variables bind)." ;;
    "latch: cache buffers chains") echo "Bloques calientes en memoria: muchas sesiones leyendo los mismos bloques (SQL con muchos gets)." ;;
    "latch"*) echo "Contencion por un latch (estructura de memoria compartida)." ;;
    "buffer busy waits") echo "Bloque ocupado por otra sesion (inserts/updates concurrentes sobre el mismo bloque)." ;;
    "free buffer waits") echo "DBWR no alcanza a escribir a disco: escritura lenta o buffer cache insuficiente." ;;
    "gc buffer busy"*) echo "RAC: bloque caliente usado al mismo tiempo desde ambos nodos." ;;
    "gc "*) echo "RAC: pedir bloques al otro nodo por el interconnect. Mucho = los mismos datos se usan en ambos nodos." ;;
    "resmgr:cpu quantum") echo "Resource Manager LIMITA la CPU: plan activo, instance caging o el tope de 16 hilos de Standard Edition 2." ;;
    "SQL*Net message from dblink") echo "Esperando respuesta de una BD remota (DB link)." ;;
    "SQL*Net more data"*) echo "Transfiriendo volumen de datos con la aplicacion." ;;
    "SQL*Net break/reset to client") echo "Errores repetidos en las llamadas de la aplicacion." ;;
    "PX Deq"*) echo "Coordinacion de consultas en paralelo (PX)." ;;
    "control file"*) echo "Lectura/escritura del controlfile (consultas de backup/archivelog, checkpoints)." ;;
    "ASM IO for non-blocking poll") echo "Espera de I/O sobre ASM: tratarla como lectura/escritura a disco." ;;
    "row cache lock"|"row cache mutex") echo "Contencion en el diccionario (secuencias NOCACHE, DDL frecuente, muchas conexiones nuevas)." ;;
    "Disk file operations I/O") echo "Abrir/cerrar datafiles: muchos procesos nuevos (muchas conexiones nuevas)." ;;
    "log buffer space") echo "Se genera redo mas rapido de lo que LGWR alcanza a escribir." ;;
    "db file parallel write") echo "DBWR escribiendo bloques modificados a disco." ;;
    "db file async I/O submit") echo "DBWR enviando escrituras asincronas." ;;
    "kksfbc child completion") echo "Espera por la creacion de un cursor hijo (parsing)." ;;
    "flashback log file write") echo "RVWR escribiendo flashback logs (Flashback Database activo): suma I/O de escritura." ;;
    "LGWR any worker group"|"LGWR all worker groups"|"LGWR worker group ordering") echo "Coordinacion interna de LGWR con sus procesos de escritura de redo." ;;
    "gcs yield cpu"|"gcs remote message"|"ges remote message") echo "RAC: proceso LMS/LMD esperando o cediendo CPU (normal en RAC)." ;;
    "log file sequential read") echo "Lectura de redo logs (archivado, Data Guard, LogMiner/GoldenGate)." ;;
    "db file single write") echo "Escritura de un bloque de cabecera de datafile (checkpoint/creacion de archivos)." ;;
    "PGA memory operation") echo "Asignando/liberando memoria PGA (colecciones grandes, sorts)." ;;
    "Data file init write") echo "Formateando bloques nuevos de un datafile (crecimiento/autoextend)." ;;
    "Streams AQ: waiting for messages in the queue"|"jobq slave wait"|"SQL*Net message from client") echo "OCIOSO: la sesion espera trabajo. No consume recursos." ;;
    *) echo "" ;;
  esac
}
explain_class() {
  case "$1" in
    CPU) echo "Trabajo en CPU (incluye espera en la cola de CPU del SO)." ;;
    "User I/O") echo "Lecturas/escrituras de datos de las sesiones (SQL leyendo disco)." ;;
    "System I/O") echo "I/O de procesos internos (LGWR, DBWR, archivado, controlfile)." ;;
    Concurrency) echo "Competencia por lo mismo: mutex, latches, bloques calientes, library cache." ;;
    Application) echo "Bloqueos causados por la aplicacion (filas sin commit, FK sin indice)." ;;
    Cluster) echo "RAC: bloques viajando entre nodos por el interconnect." ;;
    Commit) echo "Commits esperando la escritura del redo (log file sync)." ;;
    Configuration) echo "Configuracion: redo pequeno, archivado detenido, log buffer, espacio." ;;
    Scheduler) echo "Resource Manager limitando CPU." ;;
    Network) echo "Red / aplicacion: SQL*Net, DB links." ;;
    Administrative) echo "Operaciones administrativas (rebuild, backup...)." ;;
    Queueing) echo "Colas AQ / Streams." ;;
    *) echo "Otras esperas: revisar el evento especifico." ;;
  esac
}
cls_letter() {
  case "$1" in
    CPU) echo C ;; "User I/O"|"System I/O") echo I ;; Concurrency) echo X ;; Application) echo L ;;
    Cluster) echo G ;; Commit) echo K ;; Scheduler) echo S ;; Configuration) echo F ;; *) echo O ;;
  esac
}
LEGEND="C=CPU I=I/O X=Concurrencia L=Bloqueos G=RAC(gc) K=Commit S=ResourceMgr F=Configuracion O=Otros |=CPU_COUNT"

# =============================================================================
#  GLOSARIO (--glosario)
# =============================================================================
glosario() {
cat <<'EOG'
==============================================================================
 GLOSARIO DIAG_CONSUMO - como leer el diagnostico y aprender en el camino
==============================================================================
COMO LEER EL PANEL (de arriba hacia abajo, en ese orden se explica en la sesion)
 Titular            Estado (NORMAL / ATENCION / CRITICO) y la causa principal en
                    una frase. "Verificacion cruzada" dice si el SO y la BD
                    cuentan la misma historia: si no coinciden, repetir con -i 30.
 1. ESTA SATURADO?  Una barra por recurso = capacidad usada. Verde OK, amarillo
                    atencion, rojo critico. Si todo esta verde, el servidor NO
                    es el problema: mirar aplicacion, red o el periodo exacto.
 2. QUIEN CONSUME?  Reparte la CPU consumida entre duenos. Si la BD tiene la
                    mayor parte, seguir con 3 y 4; si no, escalar al dueno.
 3. EN QUE SE VA    De cada 100 sesiones activas, cuantas estaban en CPU, I/O,
    EL TIEMPO?      bloqueos, etc. Dice QUE TIPO de problema es.
 4. QUE SQL / APP?  Los SQL que explican la carga (por actividad, CPU y disco)
                    y la aplicacion de origen: a quien llamar.
 5. QUE HACER?      Acciones en orden. AHORA = alivio inmediato; PRONTO = bajo
                    esfuerzo; PLANIFICAR = requiere ventana o desarrollo. Cada
                    una trae el comando para VERIFICAR antes de actuar.
 Regla de oro: no concluir con UN solo dato. Buscar que SO y BD cuenten la
 misma historia. Ej.: CPU 95% en el SO + 80% "ON CPU" en la BD + un SQL_ID
 con 70% de la actividad + ese PID en el cruce = causa demostrada.
 El detalle (-d o el reporte guardado) trae la evidencia de cada punto.

SISTEMA OPERATIVO
 CPU usuario       Tiempo ejecutando programas (Oracle ejecutando SQL/PLSQL).
 CPU sistema       Tiempo del kernel: I/O, red, memoria, crear procesos.
                   >20% sostenido: muchas conexiones nuevas, paginacion o I/O.
 iowait            CPU LIBRE mientras hay I/O pendiente. NO es consumo de CPU;
                   indica procesos esperando disco.
 steal             CPU que el hipervisor (OCI, VMware) no entrego a la VM.
                   >5% sostenido = problema de plataforma, no de la BD.
 Cola de CPU       Procesos listos para ejecutar (vmstat "r"). Si supera el
                   numero de CPUs hay fila: los procesos esperan turno.
 Estado D          Proceso bloqueado esperando disco o NFS (vmstat "b"). No usa
                   CPU pero SUBE el load average.
 Load average      Promedio (1/5/15 min) de procesos en CPU + en cola + en D.
                   Comparar con el numero de CPUs. Load alto con CPU baja =
                   problema de I/O o NFS, no de CPU.
 PSI (presion)     /proc/pressure: % del tiempo en que hubo procesos FRENADOS
                   esperando CPU, memoria o I/O. Es la medida mas directa de
                   "falta recurso": 0% = nadie espero. Memoria > 10% o I/O > 25%
                   = los procesos ya se estan frenando. (kernel 4.20+ / UEK6+;
                   en RHEL 8 requiere psi=1 en el arranque.)
 OOM killer        Cuando la memoria se agota el kernel MATA un proceso. Si el
                   contador sube, hubo falta real de memoria:
                   dmesg -T | grep -i 'killed process'
 MemAvailable      Memoria realmente disponible (libre + cache recuperable).
                   Linux usa la RAM libre como cache: "free" bajo es normal.
 HugePages         Memoria reservada en paginas de 2 MB (en vez de 4 KB) para
                   la SGA. Analogia: un libro con indice por capitulos y no por
                   palabras. Cada proceso conectado necesita su "indice" de la
                   SGA; con paginas de 4 KB ese indice es enorme (PageTables de
                   varios GB). Beneficios: menos memoria del kernel, la SGA no
                   va a swap, menos CPU de sistema. "free" la muestra como usada.
                   Viable si: sin AMM (memory_target=0, MOS 749851.1), THP=never
                   (1557478.1), memlock >= SGA (361468.1), RAM suficiente para
                   SGA + PGA + SO, y ventana para reiniciar. Calculo exacto:
                   hugepages_settings.sh (401749.1). use_large_pages=ONLY
                   (1392497.1). Que es y que no es: MOS 361323.1.
 PageTables        Tablas de paginas del kernel. Varios GB = SGA grande sin
                   HugePages (cada proceso mapea la SGA en paginas de 4 KB).
 THP               Transparent HugePages. Oracle recomienda deshabilitarlas
                   (never): causan pausas y consumo de CPU de kernel.
 Swap usado        Paginas que alguna vez se movieron a disco. Por si solo NO
                   es problema. El problema es la ACTIVIDAD de swap (paginas/s).
 Paginando         Swap con actividad, kswapd gastando CPU o fallos mayores
                   altos. Puede pasar con "disponible" alto: la cache de
                   archivos se libera, pero la SGA y la PGA no.
 Disco de swap     Si el disco de swap esta lento (cientos de ms) es una
                   CONSECUENCIA del paginado, no un problema de los datafiles.
 Doble cache       Datafiles en filesystem sin direct I/O (filesystemio_options
                   distinto de SETALL): cada bloque esta en la SGA y en la cache
                   de Linux. Compiten por la misma RAM.
 Reclamo directo   El kernel libera memoria "en linea" porque no habia: los
                   procesos se frenan. Senal fuerte de presion de memoria.
 kswapd            Hilo del kernel que libera memoria. Si consume CPU = presion.
 Latencia (await)  ms promedio por operacion de disco. Es lo que siente la BD:
                   <5 ms excelente, 5-10 normal, 10-25 lento, >25 critico
                   (en flash/NVMe lo normal es <2 ms).
 %util             Tiempo con I/O pendiente. En SAN, NVMe y block volumes de OCI
                   100% NO siempre es saturacion (atienden en paralelo). Mirar
                   la latencia.
 RssAnon           Memoria privada de un proceso (en Oracle se parece a la PGA).
                   El RSS de procesos Oracle incluye SGA compartida: no se suma.
 ps %CPU           Ojo: "ps" muestra el PROMEDIO de toda la vida del proceso,
                   no el consumo actual. Este script mide el consumo real
                   en la ventana (como top).

BASE DE DATOS
 INACTIVE          Sesion conectada esperando que la aplicacion le pida algo.
                   No usa CPU, pero ocupa un proceso de Linux, PGA y un cupo de
                   PROCESSES. Cientos por horas = pool sobredimensionado o
                   conexiones que la aplicacion no devuelve. Matarlas es una
                   decision del cliente (informativo): si el pool no valida
                   conexiones, la aplicacion vera errores al reutilizarlas.
 PROCESSES         Limite de procesos de la instancia. Con conexiones dedicadas,
                   cada sesion es un proceso de Linux. Al 100% nadie mas se
                   conecta (ORA-00020), ni el DBA: solo 'sqlplus -prelim'.
                   Desde 80% el script detalla sesiones por usuario/aplicacion.
 ULTIMA SENTENCIA  V$SESSION.COMMAND: SELECT, INSERT, UPDATE, DELETE, MERGE,
                   PL/SQL... En ACTIVE es lo que ejecuta ahora; en INACTIVE es
                   lo ultimo que ejecuto (en pools suele ser un SELECT).
 NUEV15            Conexiones abiertas en los ultimos 15 min que siguen vivas:
                   dice QUIEN esta haciendo crecer los procesos.
 KILL vs pool      Matar una sesion de un pool de conexiones no la elimina para
                   siempre: el pool abre otra. Muchos KILL SESSION por hora y
                   procesos jovenes = ciclo matar -> reconectar.
 SE2 (16 hilos)    Standard Edition 2 limita cada BD a 16 hilos de CPU usados a
                   la vez (8 por instancia en RAC), aunque el servidor tenga mas.
                   El exceso espera en 'resmgr:cpu quantum'.
 Querys largas     Ejecucion de un SQL que lleva mas de -l minutos (def. 10).
                   AVANCE/FALTA vienen de V$SESSION_LONGOPS (solo full scans,
                   sorts, hash joins, RMAN); SUELE TARDAR = promedio historico.
 FIS/MIN           Bloques leidos de disco por minuto (FIS/s x 60). Multiplicado
                   por el tamano de bloque (8 KB normalmente) da GB/min.
 AAS               Average Active Sessions: cuantas sesiones, en promedio,
                   estaban trabajando o esperando AL MISMO TIEMPO. Es "la carga"
                   de la BD. Compararla con CPU_COUNT: AAS > CPUs = hay cola.
 DB time           Tiempo total de las sesiones dentro de la BD (CPU + esperas
                   no ociosas). AAS = DB time / tiempo transcurrido.
 ON CPU            La sesion esta en CPU... o en la cola del SO esperando CPU
                   (Oracle no lo distingue). Si "ON CPU" > CPUs, el exceso es cola.
 Espera ociosa     La sesion espera trabajo ("SQL*Net message from client",
                   "Streams AQ: waiting for messages"...). Aunque diga ACTIVE no
                   consume. El script las cuenta pero las excluye del analisis.
 EVENT sin STATE   Si STATE <> 'WAITING', la columna EVENT de V$SESSION muestra
                   el ULTIMO evento, NO el actual: la sesion esta en CPU. Error
                   clasico de diagnostico; el script ya lo corrige.
 ACTIVA n/N        En el cruce SO<->BD: en cuantas de las N muestras la sesion
                   de ese PID estaba trabajando. "llamadas cortas" = gasta CPU
                   con llamadas tan rapidas (OLTP) que no caen en las muestras.
 LAST_CALL_ET      Segundos desde que empezo la llamada actual. NO es el tiempo
                   en el evento actual (eso es "EN ESTADO" en el reporte).
 SQL_ID            Identificador del SQL. Plan:
                   SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('sql_id'));
 Gets/ejec         Bloques leidos en MEMORIA por ejecucion. Alto (>10.000 en
                   OLTP) = SQL que lee demasiado: candidato a indice o plan.
 Lect.fis/ejec     Bloques leidos de DISCO por ejecucion.
 Hard parse        Compilar un SQL nuevo. Muchos/s = SQL sin variables bind.
 Logons/s          Conexiones nuevas por segundo. Alto = pools de conexion que
                   abren y cierran. Cada conexion = un proceso nuevo en Linux.
 PGA               Memoria privada de cada sesion (sorts, hash, variables).
                   Sesiones INACTIVE de pools pueden retener cientos de MB.

CLASES DE ESPERA (en que se va el tiempo)
 CPU            Trabajo real. Revisar el SQL con mas buffer gets.
 User I/O       Lecturas de datos. Latencia buena = el SQL lee demasiado (plan);
                latencia mala = almacenamiento.
 Concurrency    Muchas sesiones compitiendo por lo mismo (mutex, latches,
                bloques calientes, library cache).
 Application    Bloqueos de la aplicacion (filas sin commit, FK sin indice).
 Cluster        RAC: bloques viajando entre nodos por el interconnect.
 Commit         log file sync: commits esperando la escritura de redo.
 Configuration  Redo pequeno, archivado detenido, espacio, log buffer.
 Scheduler      Resource Manager limitando CPU.
 Network        Transferencia con la aplicacion o DB links.
 System I/O     I/O de procesos internos (LGWR, DBWR, ARCH, controlfile).

EVENTOS FRECUENTES
EOG
  local e
  for e in "ON CPU" "db file sequential read" "db file scattered read" "direct path read" \
           "direct path read temp" "read by other session" "log file sync" "log file switch (archiving needed)" \
           "enq: TX - row lock contention" "enq: TM - contention" "cursor: pin S" "cursor: pin S wait on X" \
           "library cache lock" "latch: cache buffers chains" "buffer busy waits" "free buffer waits" \
           "gc buffer busy acquire" "gc cr request" "resmgr:cpu quantum" "row cache lock" "SQL*Net message from dblink"; do
    printf ' %-34s %s\n' "$e" "$(explain_event "$e")"
  done
cat <<'EOG'

LIMITACIONES (para no sobre-interpretar)
 - Es una foto de N segundos. Para un problema que ya paso, usar AWR/ASH
   historico (con licencia) o los archivos de OSWatcher.
 - "ON CPU" en Oracle incluye espera en la cola de CPU del SO.
 - Sin Diagnostics Pack no hay historia: solo lo que paso durante la medicion.
 - Procesos de otros usuarios: sin root no se ve su I/O por proceso.
EOG
}

# =============================================================================
#  SISTEMA OPERATIVO: RECOLECCION
# =============================================================================
os_snap() {
  local d=$1 p
  mkdir -p "$d"
  cat /proc/stat      > "$d/stat"   2>/dev/null
  cat /proc/vmstat    > "$d/vmstat" 2>/dev/null
  cat /proc/diskstats > "$d/disk"   2>/dev/null
  cat /proc/net/dev   > "$d/net"    2>/dev/null
  cat /proc/[0-9]*/stat > "$d/pstat" 2>/dev/null
  grep -sH -E '^(read|write)_bytes:' /proc/[0-9]*/io > "$d/pio" 2>/dev/null
  : > "$d/psi"
  for p in cpu memory io; do
    [ -r "/proc/pressure/$p" ] && sed "s/^/$p /" "/proc/pressure/$p" >> "$d/psi" 2>/dev/null
  done
  date +%s.%N > "$d/t"
}

# ticks de CPU: "ocupado total" (para el minigrafico de CPU por segundo)
cpu_tick() {
  local u n s i w q sq st
  read -r _ u n s i w q sq st _ < /proc/stat
  echo "$((u + n + s + q + sq)) $((u + n + s + i + w + q + sq + ${st:-0}))"
}

os_measure() {
  local i b0 t0 b1 t1
  os_snap "$TMPD/s0"
  : > "$TMPD/runq"; : > "$TMPD/cpusec"
  read -r b0 t0 < <(cpu_tick)
  for ((i = 1; i <= INTERVAL; i++)); do
    sleep 1
    awk '/^procs_running/{r=$2-1} /^procs_blocked/{b=$2} END{if(r<0)r=0; print r, b}' /proc/stat >> "$TMPD/runq"
    read -r b1 t1 < <(cpu_tick)
    [ "${t1:-0}" -gt "${t0:-0}" ] 2>/dev/null && echo $(( (b1 - b0) * 100 / (t1 - t0) )) >> "$TMPD/cpusec"
    b0=$b1; t0=$t1
  done
  os_snap "$TMPD/s1"
  ps -e -o pid= -o user= -o args= 2>/dev/null | awk '{p=$1; u=$2; $1=""; $2=""; sub(/^ +/,""); gsub(/\|/,"/"); print p "|" u "|" $0}' > "$TMPD/ps"
  grep -sH '' /proc/[0-9]*/statm > "$TMPD/pmem" 2>/dev/null
  cat /proc/meminfo > "$TMPD/meminfo"
  cat /proc/loadavg > "$TMPD/loadavg"
  cat /proc/uptime  > "$TMPD/uptime"
}

# =============================================================================
#  SISTEMA OPERATIVO: ANALISIS
# =============================================================================
os_analyze() {
  local k v t0 t1 d
  t0=$(cat "$TMPD/s0/t"); t1=$(cat "$TMPD/s1/t")
  SECS=$(awk -v a="$t0" -v b="$t1" 'BEGIN{x=b-a; if (x<=0) x=1; printf "%.2f", x}')
  HZ=$(getconf CLK_TCK 2>/dev/null || echo 100)
  UPTIME=$(awk '{print $1}' "$TMPD/uptime")

  # ---- CPU global y por CPU
  while IFS='=' read -r k v; do OS[$k]=$v; done < <(awk -v secs="$SECS" '
    FILENAME==ARGV[1] { if ($1 ~ /^cpu/) for (i=2;i<=9;i++) a[$1 "," i]=$i
                        if ($1=="ctxt") c0=$2; if ($1=="processes") p0=$2; next }
    $1 ~ /^cpu/ { tot=0; for (i=2;i<=9;i++) { d[i]=$i-a[$1 "," i]; if (d[i]<0) d[i]=0; tot+=d[i] }
                  if (tot<=0) tot=1
                  us=(d[2]+d[3])*100/tot; sy=(d[4]+d[7]+d[8])*100/tot; io=d[6]*100/tot; st=d[9]*100/tot; id=d[5]*100/tot
                  if ($1=="cpu") printf "CPU_USR=%.1f\nCPU_SYS=%.1f\nCPU_IOW=%.1f\nCPU_STEAL=%.1f\nCPU_IDLE=%.1f\nCPU_BUSY=%.1f\n", us, sy, io, st, id, us+sy
                  else { n++; b=us+sy; if (b>mx) mx=b; if (b>=90) hot++ }
                  next }
    $1=="ctxt" { c1=$2 }
    $1=="processes" { p1=$2 }
    END { printf "CPU_MAXCORE=%.1f\nCPU_HOT=%d\nCTXT_S=%.0f\nFORKS_S=%.1f\n", mx, hot, (c1-c0)/secs, (p1-p0)/secs }
  ' "$TMPD/s0/stat" "$TMPD/s1/stat")

  read -r 'OS[RUNQ_AVG]' 'OS[RUNQ_MAX]' 'OS[BLK_AVG]' 'OS[BLK_MAX]' < <(awk '{r+=$1; b+=$2; n++; if($1>rm)rm=$1; if($2>bm)bm=$2} END{if(n==0)n=1; printf "%.1f %d %.1f %d\n", r/n, rm, b/n, bm}' "$TMPD/runq")
  read -r 'OS[LOAD1]' 'OS[LOAD5]' 'OS[LOAD15]' _ < "$TMPD/loadavg"

  # ---- memoria virtual (swap, fallos, reclamo, OOM killer)
  while IFS='=' read -r k v; do OS[$k]=$v; done < <(awk -v secs="$SECS" '
    FILENAME==ARGV[1] { v0[$1]=$2; next }
    { v1[$1]=$2 }
    END { for (k in v1) { d=v1[k]-v0[k]
            if (k=="pswpin") si=d; else if (k=="pswpout") so=d; else if (k=="pgmajfault") mj=d
            else if (k=="oom_kill") { od=d; ot=v1[k] }
            else if (k ~ /^pgscan_direct/) dr+=d; else if (k ~ /^pgscan_kswapd/) ks+=d; else if (k ~ /^allocstall/) al+=d }
          printf "SWAPIN_S=%.1f\nSWAPOUT_S=%.1f\nMAJFLT_S=%.1f\nSCAN_DIRECT_S=%.0f\nSCAN_KSWAPD_S=%.0f\nALLOCSTALL_S=%.1f\nOOM_D=%d\nOOM_T=%d\n", si/secs, so/secs, mj/secs, dr/secs, ks/secs, al/secs, od, ot }
  ' "$TMPD/s0/vmstat" "$TMPD/s1/vmstat")

  # ---- PSI: % del tiempo de la ventana con procesos frenados por CPU / memoria / I/O (si el kernel lo ofrece)
  OS[PSI]=0
  if [ -s "$TMPD/s0/psi" ] && [ -s "$TMPD/s1/psi" ]; then
    OS[PSI]=1
    while IFS='=' read -r k v; do OS[$k]=$v; done < <(awk -v secs="$SECS" '
      { t=0; for (i=3;i<=NF;i++) if ($i ~ /^total=/) t=substr($i,7)+0; k=toupper($1) "_" toupper($2) }
      FILENAME==ARGV[1] { a[k]=t; next }
      { if (k in a) { p=(t-a[k])/(secs*10000); if (p<0) p=0; if (p>100) p=100; printf "PSI_%s=%.0f\n", k, p } }
    ' "$TMPD/s0/psi" "$TMPD/s1/psi")
  fi

  # ---- meminfo
  while IFS='=' read -r k v; do OS[$k]=$v; done < <(awk '
    { gsub(":",""); m[$1]=$2 }
    END { tot=m["MemTotal"]; if ("MemAvailable" in m) av=m["MemAvailable"]; else av=m["MemFree"]+m["Buffers"]+m["Cached"]
          hs=m["Hugepagesize"]; if (hs=="") hs=2048
          printf "MEM_TOTAL_MB=%.0f\nMEM_AVAIL_MB=%.0f\nMEM_AVAIL_PCT=%.1f\n", tot/1024, av/1024, (tot>0 ? av*100/tot : 0)
          ef=tot-m["HugePages_Total"]*hs; if (ef<=0) ef=tot
          printf "MEM_EFF_MB=%.0f\nMEM_AVAIL_EFF_PCT=%.1f\n", ef/1024, av*100/ef
          printf "MEM_FREE_MB=%.0f\nMEM_CACHED_MB=%.0f\nSHMEM_MB=%.0f\nPAGETABLES_MB=%.0f\nANONHUGE_MB=%.0f\n", m["MemFree"]/1024, (m["Cached"]+m["Buffers"])/1024, m["Shmem"]/1024, m["PageTables"]/1024, m["AnonHugePages"]/1024
          printf "SWAP_TOTAL_MB=%.0f\nSWAP_USED_MB=%.0f\n", m["SwapTotal"]/1024, (m["SwapTotal"]-m["SwapFree"])/1024
          printf "HP_TOTAL=%d\nHP_FREE=%d\nHP_RSVD=%d\nHP_SIZE_KB=%d\n", m["HugePages_Total"], m["HugePages_Free"], m["HugePages_Rsvd"], hs
          printf "HP_TOTAL_MB=%.0f\nHP_USED_MB=%.0f\nHP_UNUSED_MB=%.0f\n", m["HugePages_Total"]*hs/1024, (m["HugePages_Total"]-m["HugePages_Free"]+m["HugePages_Rsvd"])*hs/1024, (m["HugePages_Free"]-m["HugePages_Rsvd"])*hs/1024 }
  ' "$TMPD/meminfo")
  OS[THP]=$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)
  [ -z "${OS[THP]}" ] && OS[THP]="n/d"

  # ---- procesos: CPU real en la ventana, estado, edad, fallos mayores
  awk -v hz="$HZ" -v up="$UPTIME" -v secs="$SECS" '
    FILENAME==ARGV[1] { l=$0; sub(/^.*\) /,"",l); split(l,f," "); c0[$1]=f[12]+f[13]; m0[$1]=f[10]; next }
    { l=$0; p1=index(l,"("); r=l; sub(/^.*\) /,"",r)
      comm=substr(l,p1+1,length(l)-length(r)-p1-2); gsub(/\|/,"/",comm)
      split(r,f," "); c=f[12]+f[13]; age=up-f[20]/hz; if (age<0) age=0
      if ($1 in c0) dt=c-c0[$1]; else if (age<=secs+1) dt=c; else dt=0
      if (dt<0) dt=0
      dm=0; if ($1 in m0) dm=f[10]-m0[$1]; if (dm<0) dm=0
      printf "%s|%s|%.1f|%.0f|%.1f|%s\n", $1, f[1], dt*100/hz/secs, age, dm/secs, comm }
  ' "$TMPD/s0/pstat" "$TMPD/s1/pstat" > "$TMPD/pcpu"

  awk -F: -v secs="$SECS" '
    FILENAME==ARGV[1] { split($1,a,"/"); v0[a[3] "," $2]=$3+0; next }
    { split($1,a,"/"); k=a[3] "," $2
      if (k in v0) { d=$3-v0[k]; if (d<0) d=0; if ($2=="read_bytes") rb[a[3]]=d; else wb[a[3]]=d; seen[a[3]]=1 } }
    END { for (p in seen) if (rb[p]+wb[p]>0) printf "%s|%.2f|%.2f\n", p, rb[p]/1048576/secs, wb[p]/1048576/secs }
  ' "$TMPD/s0/pio" "$TMPD/s1/pio" > "$TMPD/pio"

  OS[RSSANON]=1
  awk -F: -v pg="$(getconf PAGESIZE 2>/dev/null || echo 4096)" '{ split($1,a,"/"); split($2,f," "); r=f[2]*pg/1048576; v=(f[2]-f[3])*pg/1048576; if (v<0) v=0
      printf "%s|%.1f|%.1f\n", a[3], r, v }' "$TMPD/pmem" > "$TMPD/pmem2"

  # union: pid|user|cat|sid|state|cpu|rMB/s|wMB/s|edad|privadaMB|rssMB|majflt/s|comm|etiqueta|args
  awk -F'|' -v mysp="$MY_SPIDS" "$AWKLIB"'
    BEGIN { OFS="|"; n=split(mysp,ms,","); for (i=1;i<=n;i++) mine[ms[i]]=1 }
    FILENAME==ARGV[1] { st[$1]=$2; cpu[$1]=$3; age[$1]=$4; maj[$1]=$5; comm[$1]=$6; next }
    FILENAME==ARGV[2] { rb[$1]=$2; wb[$1]=$3; next }
    FILENAME==ARGV[3] { rss[$1]=$2; anon[$1]=$3; next }
    { pid=$1; if (!(pid in st)) next
      user=$2; args=$3; for (i=4;i<=NF;i++) args=args "/" $i
      c=classify(user,args,comm[pid]); split(c,cc,":"); cat=cc[1]; sid=cc[2]
      if (pid in mine) cat="SELF"
      print pid, user, cat, sid, st[pid], cpu[pid], rb[pid]+0, wb[pid]+0, age[pid], anon[pid]+0, rss[pid]+0, maj[pid], comm[pid], catlabel(cat,sid,user,comm[pid]), args }
  ' "$TMPD/pcpu" "$TMPD/pio" "$TMPD/pmem2" "$TMPD/ps" > "$TMPD/procs"

  awk -F'|' '{ c[$14]+=$6; n[$14]++ } END { for (k in c) if (c[k]>0) printf "%s|%.1f|%d\n", k, c[k], n[k] }' "$TMPD/procs" | sort -t'|' -k2,2nr > "$TMPD/catcpu"
  awk -F'|' '{ c[$14]+=$10 } END { for (k in c) if (c[k]>0) printf "%s|%.0f\n", k, c[k] }' "$TMPD/procs" | sort -t'|' -k2,2nr > "$TMPD/catmem"
  OS[PROC_CPU]=$(awk -F'|' '{s+=$6} END{printf "%.1f", s}' "$TMPD/procs")
  OS[KSWAPD_CPU]=$(awk -F'|' '$3=="KSWAPD"{s+=$6} END{printf "%.1f", s}' "$TMPD/procs")
  OS[CAT_DB_CPU]=$(awk -F'|' '$3=="DBFG"||$3=="DBBG"{s+=$6} END{printf "%.1f", s}' "$TMPD/procs")

  # procesos en estado D (con la funcion del kernel donde estan detenidos)
  : > "$TMPD/dstate"
  while IFS='|' read -r d rest; do
    w=$(cat "/proc/$d/wchan" 2>/dev/null); { [ -z "$w" ] || [ "$w" = 0 ]; } && w="(no disponible)"
    printf '%s|%s|%s\n' "$d" "$w" "$rest" >> "$TMPD/dstate"
  done < <(awk -F'|' '$5=="D"' "$TMPD/procs")
  OS[D_NOW]=$(wc -l < "$TMPD/dstate" | tr -d ' ')
  OS[D_NFS]=$(awk -F'|' '$2 ~ /(nfs|rpc)/' "$TMPD/dstate" | wc -l | tr -d ' ')

  # ---- discos
  {
    for d in /sys/block/dm-*; do
      [ -r "$d/dm/name" ] && echo "M|${d##*/}|$(cat "$d/dm/name")"
      for sl in "$d"/slaves/*; do
        [ -e "$sl" ] || continue
        echo "L|${sl##*/}|${d##*/}"
        par=$(basename "$(dirname "$(readlink -f "/sys/class/block/${sl##*/}")")")
        [ -n "$par" ] && [ "$par" != block ] && [ "$par" != "${sl##*/}" ] && echo "L|$par|${d##*/}"
      done
    done
    awk '$1 ~ /^\/dev\// {print "F|" $1 "|" $2}' /proc/mounts
    awk 'NR>1 {print "S|" $1}' /proc/swaps
  } > "$TMPD/devmap" 2>/dev/null
  awk -v secs="$SECS" '
    FILENAME==ARGV[1] { split($0,x,"|"); dv=x[2]; sub(/^\/dev\//,"",dv)
        if (x[1]=="L") { slv[x[2]]=x[3]; next }
        if (x[1]=="M") dmn[x[2]]=x[3]
        else { mp=(x[1]=="S") ? "swap" : x[3]
               if (dv ~ /^mapper\//) { sub(/^mapper\//,"",dv); if (dv in mm) mm[dv]=mm[dv] "," mp; else mm[dv]=mp }
               else { if (dv in dm) dm[dv]=dm[dv] "," mp; else dm[dv]=mp } }
        next }
    FILENAME==ARGV[2] { n=$3; for (i=4;i<=14;i++) a[n "," i]=$i; next }
    { n=$3
      if (n ~ /^(loop|ram|sr|fd|zram|nbd)/) next
      if (n ~ /^(sd|vd|xvd|hd)[a-z]+[0-9]+$/ || n ~ /^nvme[0-9]+n[0-9]+p[0-9]+$/ || n ~ /^mmcblk[0-9]+p[0-9]+$/) next
      if (!((n ",4") in a)) next
      rio=$4-a[n ",4"]; rs=$6-a[n ",6"]; rt=$7-a[n ",7"]; wio=$8-a[n ",8"]; ws=$10-a[n ",10"]; wt=$11-a[n ",11"]; tk=$13-a[n ",13"]
      ios=rio+wio; if (ios<=0 && tk<=0) next
      aw=(ios>0) ? (rt+wt)/ios : 0; util=tk/(secs*10); if (util>100) util=100
      lbl="-"
      if (n ~ /^dm-/) { lbl=dmn[n]; if (lbl in mm) lbl=lbl " " mm[lbl]; if (n in dm) lbl=lbl " " dm[n] }
      else if (n in dm) lbl=dm[n]
      else { for (k in dm) if (index(k,n)==1 && substr(k,length(n)+1) ~ /^p?[0-9]+$/) lbl=(lbl=="-" ? "" : lbl ",") dm[k] }
      top=(n in slv) ? 0 : 1
      sw=(lbl ~ /swap/) ? 1 : 0
      printf "%s|%s|%.1f|%.1f|%.2f|%.2f|%.1f|%.0f|%d|%d|%s\n", n, lbl, rio/secs, wio/secs, rs*512/1048576/secs, ws*512/1048576/secs, aw, util, top, sw, slv[n] }
  ' "$TMPD/devmap" "$TMPD/s0/disk" "$TMPD/s1/disk" > "$TMPD/disk0"
  # un disco cuyo volumen superior es de swap tambien es "de swap"
  awk -F'|' 'NR==FNR { if ($10==1) swdm[$1]=1; next } { if ($11!="" && ($11 in swdm)) $10=1; print }' OFS='|' "$TMPD/disk0" "$TMPD/disk0" > "$TMPD/disk"
  while IFS='=' read -r k v; do OS[$k]=$v; done < <(awk -F'|' '
    { iops=$3+$4
      if ($9==1) { ti+=iops; tm+=$5+$6; tr+=$5 }
      if ($10==1) { if (iops>=5 && $7>sa) { sa=$7; sad=$1 } if (iops>=5) si+=iops; next }
      if ($9==1 && iops>=10 && $7>ma) { ma=$7; mad=$1 }
      if ($9==1 && $8>mu) { mu=$8; mud=$1 } }
    END { printf "DISK_RMBS=%.1f\n", tr; printf "DISK_IOPS=%.0f\nDISK_MBS=%.1f\nDISK_MAX_AWAIT=%.1f\nDISK_MAX_AWAIT_DEV=%s\nDISK_MAX_UTIL=%.0f\nDISK_MAX_UTIL_DEV=%s\nSWAP_AWAIT=%.1f\nSWAP_AWAIT_DEV=%s\nSWAP_IOPS=%.0f\n", ti, tm, ma, mad, mu, mud, sa, sad, si }' "$TMPD/disk")

  # ---- red
  awk -v secs="$SECS" '
    FNR<=2 { next }
    FILENAME==ARGV[1] { gsub(":"," "); rx[$1]=$2; tx[$1]=$10; er[$1]=$4+$5+$12+$13; next }
    { gsub(":"," "); if ($1=="lo" || !($1 in rx)) next
      r=($2-rx[$1])/1048576/secs; t=($10-tx[$1])/1048576/secs; e=($4+$5+$12+$13)-er[$1]
      if (r+t>=0.01 || e>0) printf "%s|%.2f|%.2f|%d\n", $1, r, t, e }' "$TMPD/s0/net" "$TMPD/s1/net" > "$TMPD/net"

  # ---- filesystems (con tiempo maximo: un NFS colgado no debe colgar el diagnostico)
  local to=""; [ -n "$TIMEOUT_BIN" ] && to="$TIMEOUT_BIN 10"
  $to df -hPl -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 {u=$5; sub("%","",u); print $6 "|" $2 "|" $3 "|" $4 "|" u}' > "$TMPD/fs"
  $to df -iPl -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $5 != "-" {u=$5; sub("%","",u); print $6 "|" u}' > "$TMPD/fsi"
  df -hP /dev/shm 2>/dev/null | awk 'NR>1 {u=$5; sub("%","",u); print $6 "|" $2 "|" $3 "|" $4 "|" u}' > "$TMPD/fsshm"
  : > "$TMPD/nfs"
  local mp rc
  while read -r mp; do
    if [ -n "$TIMEOUT_BIN" ]; then "$TIMEOUT_BIN" 5 df -hP "$mp" > "$TMPD/nfs1" 2>/dev/null; rc=$?; else df -hP "$mp" > "$TMPD/nfs1" 2>/dev/null; rc=$?; fi
    if [ "$rc" = 124 ]; then echo "$mp|NO RESPONDE" >> "$TMPD/nfs"
    else awk -v m="$mp" 'NR>1 {u=$5; sub("%","",u); print m "|" $2 "|" $3 "|" u}' "$TMPD/nfs1" >> "$TMPD/nfs"; fi
  done < <(awk '$3 ~ /^nfs/ {print $2}' /proc/mounts)
}

# =============================================================================
#  SISTEMA OPERATIVO: PRESENTACION (detalle)
# =============================================================================
render_header() {
  local host osrel kern virt upd model topo inst
  host=$(${TIMEOUT_BIN:+$TIMEOUT_BIN 3} hostname -f 2>/dev/null || hostname)
  osrel=$( (. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}") )
  kern=$(uname -r)
  virt=$(systemd-detect-virt 2>/dev/null); [ -z "$virt" ] || [ "$virt" = none ] && virt=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  upd=$(awk '{printf "%d dias %d h", $1/86400, ($1%86400)/3600}' "$TMPD/uptime")
  model=$(awk -F: '/^model name/{sub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo)
  topo=$(lscpu 2>/dev/null | awk -F: '/^Socket\(s\)/{gsub(/ /,"",$2);s=$2} /^Core\(s\) per socket/{gsub(/ /,"",$2);c=$2} /^Thread\(s\) per core/{gsub(/ /,"",$2);t=$2} END{if(s!="") printf "%s socket x %s nucleos x %s hilos", s, c, t}')
  inst=$(awk -F'|' -v d=" ${DB_SIDS[*]} " '{ m=($1=="BD" && index(d, " " $2 " ")) ? " <- DIAGNOSTICADA" : ""; printf "%s%s (%s%s)", (NR>1?", ":""), $2, $1, m }' "$TMPD/instances" 2>/dev/null)
  [ -n "$SID_SRC" ] && [ "${#DB_SIDS[@]}" -gt 0 ] && inst="$inst   [seleccion: $SID_SRC]"
  section "DETALLE TECNICO  -  evidencia completa por seccion (el PANEL de arriba es el resumen)"
  printf '   %-12s: %s\n' "Servidor" "$host"
  printf '   %-12s: %s   |  kernel %s  |  encendido %s\n' "Sistema" "$osrel" "$kern" "$upd"
  printf '   %-12s: %s CPUs logicas %s  |  %s  |  plataforma: %s\n' "CPU" "$NCPU" "${topo:+($topo)}" "${model:-?}" "${virt:-?}"
  printf '   %-12s: %s GB\n' "Memoria" "$(div "${OS[MEM_TOTAL_MB]}" 1024 1)"
  printf '   %-12s: %s\n' "Instancias" "${inst:-ninguna detectada}"
  printf '   %-12s: %s s  (%s -> %s)  |  ejecutado por: %s\n' "Medicion" "$SECS" "$T_START" "$T_END" "$(id -un)"
  printf '   %-12s: %s\n' "Modo" "SOLO DIAGNOSTICO - no se ejecuto ninguna accion sobre el SO ni la BD"
  tip "Orden de lectura: [1]-[5] sistema operativo, BD-1..BD-10 base de datos y al final el VEREDICTO con todos los hallazgos." \
      "Cada seccion trae notas (i) que explican como leerla. Guia completa: ./diag_consumo.sh --glosario"
}

render_cpu() {
  local ratio lratio s1 s2 s3 s4 sev
  ratio=$(div "${OS[RUNQ_AVG]}" "$NCPU" 2); lratio=$(div "${OS[LOAD1]}" "$NCPU" 2)
  s1=$(sev_hi "${OS[CPU_BUSY]}" $CPU_WARN $CPU_CRIT)
  s2=$(sev_hi "$ratio" $RUNQ_WARN $RUNQ_CRIT)
  s3=$(sev_hi "${OS[CPU_STEAL]}" $STEAL_WARN $STEAL_CRIT)
  s4=$(sev_hi "${OS[CPU_IOW]}" $IOW_WARN $IOW_CRIT)
  sev=$(maxsev "$s1" "$s2" "$s3")
  OS[SEV_CPU]=$sev; OS[SEV_STEAL]=$s3; OS[SEV_IOW]=$s4; OS[RUNQ_RATIO]=$ratio
  section "[1] CPU DEL SERVIDOR  (pregunta 1: esta saturado?)" "$sev"
  printf '   %-24s %s %5s %%   usuario %s%% + sistema %s%%\n' "CPU usada" "$(bar "${OS[CPU_BUSY]}")" "${OS[CPU_BUSY]}" "${OS[CPU_USR]}" "${OS[CPU_SYS]}"
  printf '   %-24s %s %5s %%   %s\n' "Esperando disco (iowait)" "$(bar "${OS[CPU_IOW]}")" "${OS[CPU_IOW]}" "$(sevtag "$s4")"
  printf '   %-24s %s %5s %%   %s\n' "Robada por VM (steal)" "$(bar "${OS[CPU_STEAL]}")" "${OS[CPU_STEAL]}" "$(sevtag "$s3")"
  printf '   %-24s %s %5s %%\n' "Libre (idle)" "$(bar "${OS[CPU_IDLE]}")" "${OS[CPU_IDLE]}"
  echo
  printf '   %-24s promedio %s procesos (max %s) para %s CPUs  ->  %s por CPU  %s\n' "Cola de CPU (run queue)" "${OS[RUNQ_AVG]}" "${OS[RUNQ_MAX]}" "$NCPU" "$ratio" "$(sevtag "$s2")"
  printf '   %-24s promedio %s (max %s) procesos en estado D (esperando disco/NFS)\n' "Bloqueados en I/O" "${OS[BLK_AVG]}" "${OS[BLK_MAX]}"
  printf '   %-24s %s / %s / %s  (1/5/15 min)  ->  %s por CPU\n' "Load average" "${OS[LOAD1]}" "${OS[LOAD5]}" "${OS[LOAD15]}" "$lratio"
  printf '   %-24s %s de %s CPUs sobre 90%%  (la mas cargada: %s%%)\n' "CPUs saturadas" "${OS[CPU_HOT]}" "$NCPU" "${OS[CPU_MAXCORE]}"
  printf '   %-24s %s/s     cambios de contexto: %s/s\n' "Procesos nuevos (fork)" "${OS[FORKS_S]}" "$(hnum "${OS[CTXT_S]}")"
  if [ "${OS[PSI]}" = 1 ]; then
    printf '   %-24s CPU %s%% | memoria %s%% (todos frenados %s%%) | I/O %s%% (todos frenados %s%%) del tiempo de la ventana\n' "Presion (PSI)" \
      "${OS[PSI_CPU_SOME]:-0}" "${OS[PSI_MEMORY_SOME]:-0}" "${OS[PSI_MEMORY_FULL]:-0}" "${OS[PSI_IO_SOME]:-0}" "${OS[PSI_IO_FULL]:-0}"
  else
    printf '   %-24s no disponible en este kernel (/proc/pressure)\n' "Presion (PSI)"
  fi
  tip "CPU usada = usuario (programas, p.ej. Oracle ejecutando SQL) + sistema (kernel: I/O, red, memoria)." \
      "iowait NO es consumo: es CPU libre mientras se espera disco. Steal = CPU que el hipervisor no entrego." \
      "Cola de CPU > numero de CPUs = los procesos hacen fila. Load alto con CPU baja = I/O o NFS (estado D)." \
      "PSI = % del tiempo con procesos FRENADOS esperando ese recurso: la medida mas directa de 'falta recurso'." \
      "Procesos nuevos/s alto en un servidor de BD suele ser una tormenta de conexiones (ver Logons/s en la BD)."
}

render_who() {
  local used total topl topc topp
  used=$(awk -v b="${OS[CPU_BUSY]}" -v n="$NCPU" 'BEGIN{printf "%.2f", b*n/100}')
  total=$(div "${OS[PROC_CPU]}" 100 2)
  section "[2] QUIEN USA LA CPU  (pregunta 2: quien consume?)"
  printf '   %-56s %8s %10s\n' "CONSUMIDOR (procesos agrupados por dueno)" "CPUs" "% DEL USO"
  head -10 "$TMPD/catcpu" | awk -F'|' -v t="${OS[PROC_CPU]}" '{ c=$2/100; p=(t>0) ? $2*100/t : 0; printf "   %-56.56s %8.2f %9.1f%%\n", $1 " (" $3 " proc.)", c, p }'
  printf '   %-56s %8s   (de %s CPUs; el SO reporta %s CPUs usadas)\n' "TOTAL medido en procesos" "$total" "$NCPU" "$used"
  IFS='|' read -r topl topc _ < <(head -1 "$TMPD/catcpu")
  topp=$(pctof "${topc:-0}" "${OS[PROC_CPU]}" 0)
  OS[TOPCAT]=$topl; OS[TOPCAT_CPUS]=$(div "${topc:-0}" 100 2); OS[TOPCAT_PCT]=$topp
  OS[TOPCAT_PID]=$(awk -F'|' -v l="$topl" '$14==l' "$TMPD/procs" | sort -t'|' -k6,6nr | head -1 | cut -d'|' -f1)
  OS[DB_SHARE]=$(pctof "${OS[CAT_DB_CPU]}" "${OS[PROC_CPU]}" 0)

  subsec "Top 15 procesos por CPU  (consumo REAL en la ventana; 100 = 1 CPU completa)"
  printf '   %-8s %-9s %6s %8s %3s  %-40s %s\n' "PID" "USUARIO" "%CPU" "EDAD" "EST" "A QUIEN PERTENECE" "COMANDO"
  sort -t'|' -k6,6nr "$TMPD/procs" | awk -F'|' '$6>0' | head -15 | awk -F'|' "$AWKLIB"'
    { printf "   %-8s %-9.9s %6.1f %8s %3s  %-40.40s %s\n", $1, $2, $6, hdur($9), $5, $14, cut($15,46) }'
  OS[YOUNG_FG]=$(awk -F'|' '$3=="DBFG" && $9<60' "$TMPD/procs" | wc -l | tr -d ' ')
  OS[ALL_FG]=$(awk -F'|' '$3=="DBFG"' "$TMPD/procs" | wc -l | tr -d ' ')
  printf '\n   Procesos de sesion Oracle (foreground): %s en total, %s con menos de 60 s de vida\n' "${OS[ALL_FG]}" "${OS[YOUNG_FG]}"
  tip "'A QUIEN PERTENECE' agrupa por dueno: si el primero es 'BD x: sesiones', el consumo viene de SQL -> ver BD-5 CRUCE." \
      "EDAD = tiempo de vida del proceso. Muchas sesiones de segundos/minutos = la aplicacion abre conexiones sin parar." \
      "EST: R=ejecutando, S=durmiendo, D=bloqueado en I/O (sube el load), Z=zombie."
}

render_mem() {
  local s1 s2 s3 s4 s5 sev swr
  swr=$(awk -v a="${OS[SWAPIN_S]}" -v b="${OS[SWAPOUT_S]}" 'BEGIN{printf "%.1f", a+b}')
  s1=$(sev_lo "${OS[MEM_AVAIL_EFF_PCT]}" $MEM_WARN $MEM_CRIT)
  s2=$(sev_hi "$swr" $SWAP_WARN $SWAP_CRIT)
  s3=0; { fge "${OS[SCAN_DIRECT_S]}" 1 || fge "${OS[KSWAPD_CPU]}" 20 || fge "${OS[MAJFLT_S]}" 50; } && s3=2
  s4=0; [ "${OS[THP]}" = "always" ] && s4=2
  s5=0; [ "${OS[HP_TOTAL]:-0}" = 0 ] && fge "${OS[PAGETABLES_MB]}" 2048 && s5=2
  sev=$(maxsev "$s1" "$s2" "$s3" "$s5")
  OS[SEV_MEM]=$sev; OS[SEV_MEM_AVAIL]=$s1; OS[SEV_SWAP]=$s2; OS[SWAP_RATE]=$swr; OS[SEV_THP]=$s4; OS[SEV_PRESS]=$s3; OS[SEV_PT]=$s5
  OS[PAGING]=0; { [ "$s2" -ge 2 ] || [ "$s3" -ge 2 ]; } && OS[PAGING]=1
  if [ "${OS[PAGING]}" = 1 ] && { fge "${OS[SWAP_AWAIT]}" "$AWAIT_CRIT" || fge "${OS[KSWAPD_CPU]}" 50 || fge "$swr" "$SWAP_CRIT"; }; then
    sev=3; OS[SEV_MEM]=3
  fi
  [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null && { sev=3; OS[SEV_MEM]=3; }
  section "[3] MEMORIA" "$sev"
  printf '   %-26s %s GB\n' "Memoria total" "$(div "${OS[MEM_TOTAL_MB]}" 1024 1)"
  if [ "${OS[HP_TOTAL]:-0}" -gt 0 ] 2>/dev/null; then
    printf '   %-26s %s GB = %s%% de la memoria fuera de HugePages (%s GB)  %s   [%s%% del total]\n' "Disponible (MemAvailable)" "$(div "${OS[MEM_AVAIL_MB]}" 1024 1)" "${OS[MEM_AVAIL_EFF_PCT]}" "$(div "${OS[MEM_EFF_MB]}" 1024 1)" "$(sevtag "$s1")" "${OS[MEM_AVAIL_PCT]}"
  else
    printf '   %-26s %s GB (%s%%)  %s   <- dato real: libre + cache recuperable\n' "Disponible (MemAvailable)" "$(div "${OS[MEM_AVAIL_MB]}" 1024 1)" "${OS[MEM_AVAIL_PCT]}" "$(sevtag "$s1")"
  fi
  printf '   %-26s %s GB libre + %s GB en cache de archivos\n' "Libre / cache" "$(div "${OS[MEM_FREE_MB]}" 1024 1)" "$(div "${OS[MEM_CACHED_MB]}" 1024 1)"
  if [ "${OS[HP_TOTAL]:-0}" -gt 0 ] 2>/dev/null; then
    printf '   %-26s %s GB reservados | %s GB en uso | %s GB sin usar  (pagina %s KB)\n' "HugePages (para la SGA)" "$(div "${OS[HP_TOTAL_MB]}" 1024 1)" "$(div "${OS[HP_USED_MB]}" 1024 1)" "$(div "${OS[HP_UNUSED_MB]}" 1024 1)" "${OS[HP_SIZE_KB]}"
  else
    printf '   %-26s no configuradas (HugePages_Total=0)\n' "HugePages (para la SGA)"
  fi
  printf '   %-26s %s GB  (/dev/shm: AMM, ASM o segmentos compartidos sin HugePages)\n' "Memoria compartida" "$(div "${OS[SHMEM_MB]}" 1024 1)"
  if [ "$s5" -ge 2 ]; then
    printf '   %-26s %s GB  %s  <- alto: memoria compartida (SGA) SIN HugePages; cada proceso mapea la SGA en paginas de 4 KB\n' "Tablas de paginas" "$(div "${OS[PAGETABLES_MB]}" 1024 2)" "$(sevtag 2)"
  else
    printf '   %-26s %s GB\n' "Tablas de paginas" "$(div "${OS[PAGETABLES_MB]}" 1024 2)"
  fi
  printf '   %-26s %s  %s\n' "Transparent HugePages" "${OS[THP]}" "$( [ "$s4" = 2 ] && sevtag 2 || sevtag 0 )"
  printf '   %-26s %s GB total, %s GB usado  |  actividad: %s pag/s entrada, %s pag/s salida  %s\n' "Swap" "$(div "${OS[SWAP_TOTAL_MB]}" 1024 1)" "$(div "${OS[SWAP_USED_MB]}" 1024 1)" "${OS[SWAPIN_S]}" "${OS[SWAPOUT_S]}" "$(sevtag "$s2")"
  printf '   %-26s fallos mayores %s/s | reclamo directo %s pag/s | kswapd %s%% CPU  %s\n' "Presion de memoria" "${OS[MAJFLT_S]}" "${OS[SCAN_DIRECT_S]}" "${OS[KSWAPD_CPU]}" "$(sevtag "$s3")"
  printf '   %-26s %s durante la medicion | %s desde el arranque del servidor  %s\n' "OOM killer (procesos muertos)" "${OS[OOM_D]:-0}" "${OS[OOM_T]:-0}" "$( [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null && sevtag 3 || { [ "${OS[OOM_T]:-0}" -gt 0 ] 2>/dev/null && sevtag 1 || sevtag 0; } )"
  [ "${OS[PAGING]}" = 1 ] && [ "$s1" = 0 ] && printf '   %s-> Hay memoria "disponible" (cache de archivos) y aun asi el kernel pagina: la memoria compartida (SGA) y la PGA no se pueden liberar como la cache.%s\n' "$cY" "$cN"
  subsec "Memoria privada por dueno (residente - compartida; en Oracle se parece a la PGA)"
  head -6 "$TMPD/catmem" | awk -F'|' '{ printf "   %-56.56s %8.1f GB\n", $1, $2/1024 }'
  subsec "Top 8 procesos por memoria privada"
  printf '   %-8s %-9s %10s %10s  %-40s %s\n' "PID" "USUARIO" "PRIVADA MB" "RSS MB" "A QUIEN PERTENECE" "COMANDO"
  sort -t'|' -k10,10nr "$TMPD/procs" | head -8 | awk -F'|' "$AWKLIB"'{ printf "   %-8s %-9.9s %10.0f %10.0f  %-40.40s %s\n", $1, $2, $10, $11, $14, cut($15,40) }'
  tip "Linux usa la RAM libre como cache: 'free' bajo es normal. El dato que importa es MemAvailable." \
      "Con HugePages, la memoria reservada para la SGA nunca cuenta como disponible: el % se mide sobre el resto de la RAM." \
      "Swap USADO no es problema por si solo; el problema es la ACTIVIDAD de swap (pag/s > 0 sostenido)." \
      "HugePages aparecen como 'usadas' en free aunque la SGA no las ocupe todas. La SGA debe caber en ellas." \
      "El RSS de procesos Oracle incluye la SGA compartida: por eso aqui se usa memoria PRIVADA." \
      "Paginando = swap con actividad, kswapd gastando CPU o fallos mayores altos: los procesos se frenan esperando memoria." \
      "OOM killer > 0 = el kernel mato procesos por falta de memoria: dmesg -T | grep -i 'killed process'"
}

render_disk() {
  local s1 s2 sev
  local hid
  s1=$(sev_hi "${OS[DISK_MAX_AWAIT]}" $AWAIT_WARN $AWAIT_CRIT)
  s2=$(sev_hi "${OS[CPU_IOW]}" $IOW_WARN $IOW_CRIT)
  sev=$(maxsev "$s1" "$s2")
  [ "${OS[D_NFS]:-0}" -gt 0 ] && sev=3
  OS[SEV_IO]=$sev; OS[SEV_AWAIT]=$s1
  section "[4] DISCO (I/O)" "$sev"
  printf '   Total: %s IOPS, %s MB/s  |  peor latencia (datos): %s ms (%s)  |  mayor %%util: %s%% (%s)\n' "${OS[DISK_IOPS]}" "${OS[DISK_MBS]}" "${OS[DISK_MAX_AWAIT]}" "${OS[DISK_MAX_AWAIT_DEV]:--}" "${OS[DISK_MAX_UTIL]}" "${OS[DISK_MAX_UTIL_DEV]:--}"
  if fge "${OS[SWAP_AWAIT]}" "$AWAIT_WARN"; then
    printf '   %sDisco de SWAP (%s): %s ms con %s IOPS -> lento por el PAGINADO (ver [3] MEMORIA); no es la latencia de los datafiles.%s\n' "$cY" "${OS[SWAP_AWAIT_DEV]}" "${OS[SWAP_AWAIT]}" "${OS[SWAP_IOPS]}" "$cN"
  fi
  echo
  if [ -s "$TMPD/disk" ]; then
    printf '   %-9s %-30s %8s %8s %9s %9s %10s %6s\n' "DISP." "USO (montaje / LVM)" "LECT/s" "ESCR/s" "LECT MB/s" "ESCR MB/s" "LATENCIA" "%UTIL"
    awk -F'|' '$9==1' "$TMPD/disk" | sort -t'|' -k8,8nr -k3,3nr | head -12 | awk -F'|' -v w="$AWAIT_WARN" -v c="$AWAIT_CRIT" -v mapf="$TMPD/asmmap" '
      BEGIN { while ((getline l < mapf) > 0) { split(l, x, "|"); asm[x[1]]=x[2] } }
      { if ($2=="-" && ($1 in asm)) $2=asm[$1]
        m=""; if ($10==1 && $7>=w) m=" <-- SWAP: lento por paginado"; else if ($3+$4>=10 && $7>=c) m=" <-- CRITICO"; else if ($3+$4>=10 && $7>=w) m=" <-- lento"
        printf "   %-9s %-30.30s %8.1f %8.1f %9.2f %9.2f %8.1fms %5d%%%s\n", $1, $2, $3, $4, $5, $6, $7, $8, m }'
    hid=$(awk -F'|' '$9==0' "$TMPD/disk" | wc -l | tr -d ' ')
    [ "$hid" -gt 0 ] && printf '   (%s discos fisicos bajo LVM/multipath no se repiten: su I/O ya esta en el volumen de arriba)\n' "$hid"
  else
    echo "   Sin actividad de disco medible en la ventana."
  fi
  subsec "Top 8 procesos por I/O (MB/s; sin root solo se ven los procesos del usuario actual)"
  printf '   %-8s %-9s %9s %9s %3s  %-40s %s\n' "PID" "USUARIO" "LECT MB/s" "ESCR MB/s" "EST" "A QUIEN PERTENECE" "COMANDO"
  awk -F'|' '($7+$8)>0' "$TMPD/procs" | sort -t'|' -k7,7nr | head -8 | awk -F'|' "$AWKLIB"'{ printf "   %-8s %-9.9s %9.2f %9.2f %3s  %-40.40s %s\n", $1, $2, $7, $8, $5, $14, cut($15,40) }'
  if [ -s "$TMPD/dstate" ]; then
    subsec "Procesos en estado D en este instante (bloqueados esperando I/O)"
    printf '   %-8s %-9s %-24s %-40s %s\n' "PID" "USUARIO" "ESPERANDO EN (kernel)" "A QUIEN PERTENECE" "COMANDO"
    head -10 "$TMPD/dstate" | awk -F'|' "$AWKLIB"'{ printf "   %-8s %-9.9s %-24.24s %-40.40s %s\n", $1, $3, $2, $15, cut($16,40) }'
    [ "${OS[D_NFS]:-0}" -gt 0 ] && printf '   %s%s procesos detenidos en funciones de NFS: revisar el NFS (posible punto de montaje colgado).%s\n' "$cR" "${OS[D_NFS]}" "$cN"
  fi
  tip "LATENCIA (await) es lo que siente la BD por cada I/O: <5 ms excelente, 5-10 normal, 10-25 lento, >25 critico." \
      "%UTIL cerca de 100 en SAN/NVMe/block volumes NO siempre es saturacion (atienden en paralelo): mire la latencia." \
      "Discos sin montaje y con mucha actividad suelen ser discos de ASM (los datafiles de la BD)." \
      "Un disco de SWAP lento es consecuencia de falta de memoria, no un problema del almacenamiento de la BD."
}

render_fs_net() {
  local sev=0 s mp sz us pc
  while IFS='|' read -r mp sz us _ pc; do s=$(sev_hi "$pc" $FS_WARN $FS_CRIT); [ "$s" -gt "$sev" ] && sev=$s; done < "$TMPD/fs"
  grep -q 'NO RESPONDE' "$TMPD/nfs" && sev=3
  OS[SEV_FS]=$sev
  section "[5] ESPACIO EN FILESYSTEMS Y RED" "$sev"
  printf '   %-34s %8s %8s %8s %6s\n' "PUNTO DE MONTAJE" "TAMANO" "USADO" "LIBRE" "USO"
  sort -t'|' -k5,5nr "$TMPD/fs" | head -10 | awk -F'|' -v w="$FS_WARN" -v c="$FS_CRIT" '
    { m=""; if ($5>=c) m="  <-- CRITICO"; else if ($5>=w) m="  <-- atencion"; else if ($5>=w-5) m="  <-- cerca del umbral"
      printf "   %-34.34s %8s %8s %8s %5s%%%s\n", $1, $2, $3, $4, $5, m }'
  awk -F'|' '$2>=85 {printf "   Inodos: %s usa %s%% de inodos  <-- revisar archivos pequenos (trazas/audit)\n", $1, $2}' "$TMPD/fsi"
  awk -F'|' '{printf "   %-34.34s %8s %8s %8s %5s%%  (memoria compartida: AMM/ASM)\n", $1, $2, $3, $4, $5}' "$TMPD/fsshm"
  if [ -s "$TMPD/nfs" ]; then
    while IFS='|' read -r mp sz us pc; do
      if [ "$sz" = "NO RESPONDE" ]; then printf '   %sNFS %-30s NO RESPONDE en 5 s  <-- procesos que lo usen quedaran en estado D%s\n' "$cR" "$mp" "$cN"; add_find 3 "NFS $mp no responde: procesos que lo usen quedan colgados en estado D y suben el load average."
      else printf '   NFS %-30s %8s %8s %5s%%  responde OK\n' "$mp" "$sz" "$us" "$pc"; fi
    done < "$TMPD/nfs"
  fi
  if [ -s "$TMPD/net" ]; then
    subsec "Red (MB/s en la ventana)"
    printf '   %-14s %10s %10s %10s\n' "INTERFAZ" "RECIBE" "ENVIA" "ERR/DROP"
    sort -t'|' -k2,2nr "$TMPD/net" | head -6 | awk -F'|' '{ printf "   %-14s %10.2f %10.2f %10d%s\n", $1, $2, $3, $4, ($4>0 ? "  <-- errores/descartes" : "") }'
  fi
  tip "Filesystem >90% (o la FRA llena) puede DETENER la BD (archivado, trazas, auditoria)." \
      "Un NFS que no responde deja procesos en estado D: el load sube sin consumo de CPU."
}

# =============================================================================
#  BASE DE DATOS: DETECCION Y EJECUCION
# =============================================================================
detect_instances() {
  ps -e -o pid= -o user= -o args= 2>/dev/null | awk '
    { a=$3; t=""
      if (a ~ /^ora_pmon_./) { t="BD"; s=a; sub(/^ora_pmon_/,"",s) }
      else if (a ~ /^asm_pmon_./) { t="ASM"; s=a; sub(/^asm_pmon_/,"",s) }
      else if (a ~ /^apx_pmon_./) { t="APX"; s=a; sub(/^apx_pmon_/,"",s) }
      else if (a ~ /^mdb_pmon_./) { t="GIMR"; s=a; sub(/^mdb_pmon_/,"",s) }
      if (t!="") print t "|" s "|" $1 "|" $2 }' > "$TMPD/instances"
}

find_oh() {  # sid pid_pmon
  local sid=$1 pid=$2 exe oh=""
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null); exe=${exe% (deleted)}
  if [ -n "$exe" ]; then oh=${exe%/bin/oracle}; [ -x "$oh/bin/sqlplus" ] && { echo "$oh"; return; }; oh=""; fi
  if [ -r /etc/oratab ]; then
    oh=$(awk -F: -v s="$sid" '$1==s {print $2; exit}' /etc/oratab)
    [ -z "$oh" ] && oh=$(awk -F: -v s="$sid" '$1 !~ /^#/ && $1!="" && index(s,$1)==1 && length($1)>l {l=length($1); h=$2} END{print h}' /etc/oratab)
  fi
  [ -z "$oh" ] && oh=$ORACLE_HOME
  echo "$oh"
}

run_sql() {  # sid oh owner archivo_sql archivo_salida timeout
  local sid=$1 oh=$2 owner=$3 f=$4 out=$5 tmo=$6
  if [ ! -x "$oh/bin/sqlplus" ]; then
    echo "ERROR: no se encontro sqlplus en '$oh/bin' (ORACLE_HOME de $sid). Exporte ORACLE_HOME o revise /etc/oratab." > "$out"; return 2
  fi
  if [ "$(id -u)" = 0 ] && [ -n "$owner" ] && [ "$owner" != root ]; then
    chmod 644 "$f" 2>/dev/null
    su -s /bin/bash "$owner" -c "export ORACLE_SID='$sid' ORACLE_HOME='$oh' LD_LIBRARY_PATH='$oh/lib' NLS_LANG=AMERICAN_AMERICA.AL32UTF8; cd /tmp; exec ${TIMEOUT_BIN:+$TIMEOUT_BIN -k 5 $tmo} '$oh/bin/sqlplus' -S -L '$CONNECT' @'$f'" > "$out" 2>&1 < /dev/null
  else
    ( cd /tmp && ORACLE_SID=$sid ORACLE_HOME=$oh LD_LIBRARY_PATH=$oh/lib NLS_LANG=AMERICAN_AMERICA.AL32UTF8 \
        ${TIMEOUT_BIN:+$TIMEOUT_BIN -k 5 $tmo} "$oh/bin/sqlplus" -S -L "$CONNECT" @"$f" ) > "$out" 2>&1 < /dev/null
  fi
}

SQLHDR='SET DEFINE OFF
SET ECHO OFF VERIFY OFF FEEDBACK OFF HEADING OFF PAGESIZE 0 LINESIZE 4000 TRIMOUT ON TRIMSPOOL ON TAB OFF
SET SQLBLANKLINES ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR CONTINUE'

# ---------- Coleccion 1: muestreo en vivo + estado (corre en paralelo con el SO)
gen_c1() {
  echo "$SQLHDR"
  sed -e "s/__NSAMP__/$INTERVAL/g" -e "s/__INACT_SEC__/$((INACT_MIN * 60))/g" <<'EOSQL'
DECLARE
  c_nsamp  CONSTANT PLS_INTEGER := __NSAMP__;
  l_ver    PLS_INTEGER := 0;
  l_me     NUMBER := TO_NUMBER(SYS_CONTEXT('USERENV','SID'));
  l_rows   SYS.ODCIVARCHAR2LIST;
  l_q      VARCHAR2(4000);
  l_t0     PLS_INTEGER;
  l_ti     PLS_INTEGER;
  l_secs   NUMBER;
  l_ncpu   NUMBER := 1;
  l_cut    DATE;
  l_tstart DATE;
  l_k      VARCHAR2(100);
  l_txt    VARCHAR2(4000);
  l_n      PLS_INTEGER := 0;
  l_p0     NUMBER := 0;
  l_p1     NUMBER := 0;
  d_ex NUMBER; d_cpu NUMBER; d_ela NUMBER; d_gets NUMBER; d_rd NUMBER; d_rws NUMBER;
  l_flag   VARCHAR2(1);
  TYPE t_num   IS TABLE OF NUMBER INDEX BY VARCHAR2(100);
  s0 t_num;
  s1 t_num;
  TYPE t_flag  IS TABLE OF VARCHAR2(1) INDEX BY VARCHAR2(30);
  l_seen t_flag;
  TYPE t_id    IS TABLE OF VARCHAR2(13) INDEX BY PLS_INTEGER;
  TYPE t_nn    IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
  b_id t_id; b_ex t_nn; b_cpu t_nn; b_ela t_nn; b_gets t_nn; b_rd t_nn; b_rows t_nn;
  TYPE t_base  IS RECORD (ex NUMBER, cpu NUMBER, ela NUMBER, gets NUMBER, rd NUMBER, rws NUMBER);
  TYPE t_btab  IS TABLE OF t_base INDEX BY VARCHAR2(13);
  base t_btab;
  TYPE t_io    IS RECORD (pr NUMBER, lio NUMBER);
  TYPE t_iotab IS TABLE OF t_io INDEX BY VARCHAR2(40);
  io0 t_iotab;
  TYPE t_k40   IS TABLE OF VARCHAR2(40) INDEX BY PLS_INTEGER;
  i_k t_k40; i_pr t_nn; i_lio t_nn;
  d_pr NUMBER; d_lio NUMBER;
  l_pct NUMBER; l_lel NUMBER; l_rem NUMBER; l_op VARCHAR2(64);
  l_sx NUMBER; l_sela NUMBER; l_srd NUMBER;

  PROCEDURE o(p VARCHAR2) IS BEGIN DBMS_OUTPUT.PUT_LINE(p); END;
  FUNCTION f(x NUMBER) RETURN VARCHAR2 IS
  BEGIN RETURN TO_CHAR(ROUND(NVL(x,0),3),'FM999999999999990.099','NLS_NUMERIC_CHARACTERS=''.,'''); END;
  FUNCTION cl(p VARCHAR2, n PLS_INTEGER) RETURN VARCHAR2 IS
  BEGIN RETURN SUBSTR(TRANSLATE(p, '|'||CHR(10)||CHR(13)||CHR(9), '/   '), 1, n); END;
  PROCEDURE zz(p_sec NUMBER) IS
  BEGIN
    IF p_sec <= 0 THEN RETURN; END IF;
    IF l_ver >= 18 THEN EXECUTE IMMEDIATE 'BEGIN DBMS_SESSION.SLEEP(:1); END;' USING p_sec;
    ELSE EXECUTE IMMEDIATE 'BEGIN DBMS_LOCK.SLEEP(:1); END;' USING p_sec; END IF;
  END;
  PROCEDURE snap(t IN OUT NOCOPY t_num) IS
  BEGIN
    FOR r IN (SELECT n, MAX(v) v FROM (
                SELECT 'SS:'||name n, value v FROM v$sysstat
                 WHERE name IN ('logons cumulative','execute count','parse count (hard)','parse count (total)',
                                'user commits','user rollbacks','user calls','session logical reads',
                                'physical read total IO requests','physical read total bytes',
                                'physical write total IO requests','physical write total bytes','redo size')
                UNION ALL
                SELECT 'TM:'||stat_name, value FROM v$sys_time_model
                 WHERE stat_name IN ('DB time','DB CPU','background cpu time','hard parse elapsed time','parse time elapsed')
                UNION ALL
                SELECT 'OS:'||stat_name, value FROM v$osstat
                 WHERE stat_name IN ('BUSY_TIME','IDLE_TIME','IOWAIT_TIME')
                UNION ALL
                SELECT 'EW:'||event, total_waits FROM v$system_event
                 WHERE event IN ('db file sequential read','cell single block physical read','log file sync','log file parallel write','db file scattered read','direct path read')
                UNION ALL
                SELECT 'ET:'||event, time_waited_micro FROM v$system_event
                 WHERE event IN ('db file sequential read','cell single block physical read','log file sync','log file parallel write','db file scattered read','direct path read'))
              GROUP BY n) LOOP
      t(r.n) := r.v;
    END LOOP;
  END;
BEGIN
  BEGIN DBMS_APPLICATION_INFO.SET_MODULE('DIAG_CONSUMO','muestreo'); EXCEPTION WHEN OTHERS THEN NULL; END;
  SELECT TO_NUMBER(SUBSTR(version,1,INSTR(version,'.')-1)) INTO l_ver FROM v$instance;
  FOR r IN (SELECT instance_name, host_name, version, TO_CHAR(startup_time,'YYYY-MM-DD HH24:MI') st,
                   parallel, thread#, status FROM v$instance) LOOP
    o('@@KV|INSTANCE|'||r.instance_name); o('@@KV|VERSION|'||r.version); o('@@KV|STARTUP|'||r.st);
    o('@@KV|RAC|'||r.parallel); o('@@KV|THREAD|'||r.thread#); o('@@KV|STATUS|'||r.status); o('@@KV|HOST|'||r.host_name);
  END LOOP;
  BEGIN
    FOR r IN (SELECT name, database_role, open_mode, log_mode FROM v$database) LOOP
      o('@@KV|DB_NAME|'||r.name); o('@@KV|ROLE|'||r.database_role); o('@@KV|OPEN_MODE|'||r.open_mode); o('@@KV|LOG_MODE|'||r.log_mode);
    END LOOP;
  EXCEPTION WHEN OTHERS THEN o('@@ERR|v$database|'||cl(SQLERRM,200)); END;
  FOR r IN (SELECT name, value FROM v$parameter
             WHERE name IN ('cpu_count','resource_manager_plan','threaded_execution','cluster_database',
                            'control_management_pack_access','sga_target','sga_max_size','memory_target',
                            'memory_max_target','pga_aggregate_target','pga_aggregate_limit','use_large_pages',
                            'processes','sessions','db_block_size','statistics_level','parallel_max_servers',
                            'filesystemio_options','db_cache_size')) LOOP
    o('@@PAR|'||r.name||'|'||cl(r.value,200));
  END LOOP;
  BEGIN SELECT value INTO l_ncpu FROM v$osstat WHERE stat_name = 'NUM_CPUS'; EXCEPTION WHEN OTHERS THEN l_ncpu := 1; END;
  o('@@KV|NUM_CPUS|'||l_ncpu);
  FOR r IN (SELECT p.spid FROM v$process p, v$session s WHERE s.paddr = p.addr AND s.sid = l_me) LOOP
    o('@@KV|MY_SPID|'||r.spid);
  END LOOP;

  -- Linea base (todo es lectura de memoria: V$ no toca disco)
  snap(s0);
  l_cut := SYSDATE - 1/24;
  SELECT sql_id, SUM(executions), SUM(cpu_time), SUM(elapsed_time), SUM(buffer_gets), SUM(disk_reads), SUM(rows_processed)
    BULK COLLECT INTO b_id, b_ex, b_cpu, b_ela, b_gets, b_rd, b_rows
    FROM v$sqlstats WHERE last_active_time > l_cut GROUP BY sql_id;
  FOR i IN 1 .. b_id.COUNT LOOP
    base(b_id(i)).ex := b_ex(i);   base(b_id(i)).cpu := b_cpu(i); base(b_id(i)).ela := b_ela(i);
    base(b_id(i)).gets := b_gets(i); base(b_id(i)).rd := b_rd(i); base(b_id(i)).rws := b_rows(i);
  END LOOP;
  b_id.DELETE; b_ex.DELETE; b_cpu.DELETE; b_ela.DELETE; b_gets.DELETE; b_rd.DELETE; b_rows.DELETE;
  -- Linea base de lecturas por sesion (V$SESS_IO: sin licencia)
  SELECT s.sid||','||s.serial#, io.physical_reads, io.consistent_gets + io.block_gets
    BULK COLLECT INTO i_k, i_pr, i_lio
    FROM v$session s, v$sess_io io WHERE io.sid = s.sid AND s.type = 'USER';
  FOR i IN 1 .. i_k.COUNT LOOP io0(i_k(i)).pr := i_pr(i); io0(i_k(i)).lio := i_lio(i); END LOOP;
  i_k.DELETE; i_pr.DELETE; i_lio.DELETE;
  SELECT COUNT(*) INTO l_p0 FROM v$process;
  l_tstart := SYSDATE;
  l_t0 := DBMS_UTILITY.GET_TIME;
  o('@@KV|T_START|'||TO_CHAR(SYSDATE,'HH24:MI:SS'));

  -- Muestreo de sesiones NO ociosas (equivalente a ASH, sin licencia: V$SESSION)
  l_q := q'[SELECT s.sid||'|'||s.serial#||'|'||p.spid||'|'||SUBSTR(s.type,1,1)||'|'||
    TRANSLATE(NVL(s.username,'('||NVL(REGEXP_SUBSTR(s.program,'\(([^()]+)\)\s*$',1,1,NULL,1),'?')||')'),'|',' ')||'|'||
    NVL(s.sql_id,'-')||'|'||
    CASE WHEN s.state='WAITING' THEN s.event ELSE 'ON CPU' END||'|'||
    CASE WHEN s.state='WAITING' THEN s.wait_class ELSE 'CPU' END||'|'||
    TRANSLATE(SUBSTR(NVL(s.module,'-'),1,48),'|'||CHR(10)||CHR(13),'/  ')||'|'||
    TRANSLATE(SUBSTR(NVL(s.action,'-'),1,32),'|'||CHR(10)||CHR(13),'/  ')||'|'||
    TRANSLATE(SUBSTR(NVL(s.program,'-'),1,48),'|','/')||'|'||
    TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/')||'|'||
    s.final_blocking_instance||'|'||s.final_blocking_session||'|'||
    ROUND(CASE WHEN s.state='WAITING' THEN s.wait_time_micro ELSE s.time_since_last_wait_micro END/1000)||'|'||
    s.last_call_et||'|'||]' || CASE WHEN l_ver >= 12 THEN 's.con_id' ELSE '0' END || q'[||'|'||:smp
    FROM v$session s, v$process p
    WHERE s.paddr = p.addr(+)
      AND s.status = 'ACTIVE'
      AND (s.state <> 'WAITING' OR s.wait_class <> 'Idle')
      AND s.sid <> :me]';
  FOR i IN 1 .. c_nsamp LOOP
    l_ti := DBMS_UTILITY.GET_TIME;
    EXECUTE IMMEDIATE l_q BULK COLLECT INTO l_rows USING i, l_me;
    FOR j IN 1 .. l_rows.COUNT LOOP
      o('@@S|'||l_rows(j));
      l_k := REGEXP_SUBSTR(l_rows(j),'([^|]*)(\||$)',1,6,NULL,1);
      IF l_k IS NOT NULL AND l_k <> '-' THEN l_seen(l_k) := 'Y'; END IF;
    END LOOP;
    l_n := l_n + 1;
    zz(GREATEST(0.05, 1 - (DBMS_UTILITY.GET_TIME - l_ti)/100));
  END LOOP;
  l_secs := GREATEST((DBMS_UTILITY.GET_TIME - l_t0)/100, 0.5);
  snap(s1);
  SELECT COUNT(*) INTO l_p1 FROM v$process;
  o('@@KV|PROC_T0|'||l_p0); o('@@KV|PROC_T1|'||l_p1);
  o('@@KV|NSAMP|'||l_n); o('@@KV|SECS|'||f(l_secs)); o('@@KV|T_END|'||TO_CHAR(SYSDATE,'HH24:MI:SS'));
  l_k := s1.FIRST;
  WHILE l_k IS NOT NULL LOOP
    IF s0.EXISTS(l_k) THEN o('@@LP|'||l_k||'|'||f(s1(l_k) - s0(l_k))); END IF;
    l_k := s1.NEXT(l_k);
  END LOOP;

  -- Delta exacto por SQL durante la ventana (V$SQLSTATS: sin licencia, bajo impacto)
  FOR r IN (SELECT sql_id, SUM(executions) ex, SUM(cpu_time) cpu, SUM(elapsed_time) ela, SUM(buffer_gets) gets,
                   SUM(disk_reads) rd, SUM(rows_processed) rws, COUNT(DISTINCT plan_hash_value) nphv,
                   MAX(last_active_time) lat, MAX(SUBSTR(sql_text,1,200)) txt
              FROM v$sqlstats WHERE last_active_time > l_cut GROUP BY sql_id) LOOP
    IF base.EXISTS(r.sql_id) THEN
      d_ex := r.ex - base(r.sql_id).ex; d_cpu := r.cpu - base(r.sql_id).cpu; d_ela := r.ela - base(r.sql_id).ela;
      d_gets := r.gets - base(r.sql_id).gets; d_rd := r.rd - base(r.sql_id).rd; d_rws := r.rws - base(r.sql_id).rws;
      l_flag := 'D';
    ELSIF r.lat >= l_tstart THEN
      d_ex := r.ex; d_cpu := r.cpu; d_ela := r.ela; d_gets := r.gets; d_rd := r.rd; d_rws := r.rws; l_flag := 'N';
    ELSE
      d_ex := 0; d_cpu := 0; d_ela := 0; d_gets := 0; d_rd := 0; d_rws := 0; l_flag := 'X';
    END IF;
    IF l_flag <> 'X'
       AND (d_cpu/l_secs >= 10000 OR d_rd/l_secs >= 5 OR d_ex/l_secs >= 5 OR d_ela/l_secs >= 50000)
       AND d_cpu/1000000/l_secs <= l_ncpu * 1.5 THEN
      o('@@SQLD|'||r.sql_id||'|'||l_flag||'|'||f(d_cpu/1000000)||'|'||f(d_ela/1000000)||'|'||f(d_ex)||'|'||
        f(d_gets)||'|'||f(d_rd)||'|'||f(d_rws)||'|'||r.nphv||'|'||cl(r.txt,150)||'|'||f(r.ex)||'|'||f(r.rd)||'|'||f(r.ela/1000000));
    END IF;
  END LOOP;

  -- Sesiones activas con SQL: cuanto llevan, lecturas en la ventana, avance (V$SESSION_LONGOPS) e historial del SQL
  FOR r IN (SELECT s.sid, s.serial#, p.spid, NVL(s.username,'-') un, NVL(s.machine,'-') mach, NVL(s.module,'-') modl,
                   NVL(s.program,'-') prog, s.sql_id,
                   ROUND((SYSDATE - NVL(s.sql_exec_start, SYSDATE - s.last_call_et/86400))*86400) eage,
                   s.last_call_et lce,
                   CASE WHEN s.state='WAITING' THEN s.event ELSE 'ON CPU' END ev,
                   io.physical_reads pr, io.consistent_gets + io.block_gets lio,
                   ROUND((SYSDATE - s.logon_time)*86400) lage
              FROM v$session s, v$process p, v$sess_io io
             WHERE s.paddr = p.addr(+) AND io.sid = s.sid
               AND s.type = 'USER' AND s.status = 'ACTIVE' AND s.sql_id IS NOT NULL
               AND (s.state <> 'WAITING' OR s.wait_class <> 'Idle')
               AND s.sid <> l_me) LOOP
    l_k := r.sid||','||r.serial#;
    IF io0.EXISTS(l_k) THEN d_pr := r.pr - io0(l_k).pr; d_lio := r.lio - io0(l_k).lio;
    ELSE d_pr := r.pr; d_lio := r.lio; END IF;
    l_pct := NULL; l_lel := NULL; l_rem := NULL; l_op := NULL;
    BEGIN
      SELECT ROUND(sofar/totalwork*100,1), elapsed_seconds, time_remaining, SUBSTR(opname,1,40)
        INTO l_pct, l_lel, l_rem, l_op
        FROM (SELECT sofar, totalwork, elapsed_seconds, time_remaining, opname FROM v$session_longops
               WHERE sid = r.sid AND serial# = r.serial# AND totalwork > 0 AND sofar < totalwork
               ORDER BY start_time DESC)
       WHERE ROWNUM = 1;
    EXCEPTION WHEN NO_DATA_FOUND THEN NULL; END;
    SELECT SUM(executions), SUM(elapsed_time), SUM(disk_reads) INTO l_sx, l_sela, l_srd FROM v$sqlstats WHERE sql_id = r.sql_id;
    o('@@LONG|'||r.sid||'|'||r.serial#||'|'||r.spid||'|'||cl(r.un,30)||'|'||cl(r.mach,64)||'|'||cl(r.modl,48)||'|'||cl(r.prog,48)||'|'||
      r.sql_id||'|'||r.eage||'|'||r.lce||'|'||cl(r.ev,64)||'|'||f(d_pr)||'|'||f(d_lio)||'|'||f(r.pr)||'|'||r.lage||'|'||
      l_pct||'|'||l_lel||'|'||l_rem||'|'||cl(l_op,40)||'|'||f(l_sx)||'|'||f(l_sela/1000000)||'|'||f(l_srd));
  END LOOP;

  -- Texto de los SQL vistos en el muestreo
  l_k := l_seen.FIRST;
  WHILE l_k IS NOT NULL LOOP
    BEGIN
      SELECT SUBSTR(sql_text,1,300) INTO l_txt FROM v$sqlstats WHERE sql_id = l_k AND ROWNUM = 1;
      o('@@TXT|'||l_k||'|'||cl(l_txt,150));
    EXCEPTION WHEN NO_DATA_FOUND THEN NULL; END;
    l_k := l_seen.NEXT(l_k);
  END LOOP;
EXCEPTION WHEN OTHERS THEN
  o('@@ERR|muestreo|'||cl(SQLERRM,300));
END;
/
SELECT '@@IDLE|'||event||'|'||COUNT(*) FROM v$session
 WHERE status = 'ACTIVE' AND state = 'WAITING' AND wait_class = 'Idle' AND type = 'USER'
 GROUP BY event ORDER BY COUNT(*) DESC;
SELECT '@@KV|SES_USER|'||COUNT(*) FROM v$session WHERE type = 'USER';
SELECT '@@KV|BANNER|'||banner FROM v$version WHERE banner LIKE 'Oracle%' AND ROWNUM = 1;
SELECT '@@KV|NEW_5M|'||SUM(CASE WHEN logon_time > SYSDATE - 5/1440 THEN 1 ELSE 0 END)||CHR(10)||
       '@@KV|NEW_15M|'||SUM(CASE WHEN logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END)||CHR(10)||
       '@@KV|NEW_60M|'||SUM(CASE WHEN logon_time > SYSDATE - 1/24 THEN 1 ELSE 0 END)||CHR(10)||
       '@@KV|SES_KILLED|'||SUM(CASE WHEN status = 'KILLED' THEN 1 ELSE 0 END)
  FROM v$session WHERE type = 'USER';
SELECT '@@PROCU|'||NVL(s.username,'-')||'|'||COUNT(*)||'|'||
       SUM(DECODE(s.status,'ACTIVE',1,0))||'|'||SUM(DECODE(s.status,'INACTIVE',1,0))||'|'||SUM(DECODE(s.status,'KILLED',1,0))||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= __INACT_SEC__ THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.taddr IS NOT NULL THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END)||'|'||
       SUM(DECODE(s.command,3,1,0))||'|'||SUM(DECODE(s.command,2,1,0))||'|'||SUM(DECODE(s.command,6,1,0))||'|'||
       SUM(DECODE(s.command,7,1,0))||'|'||SUM(DECODE(s.command,189,1,0))||'|'||
       SUM(CASE WHEN s.command IN (47,170) THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.command IN (0,2,3,6,7,47,170,189) THEN 0 ELSE 1 END)||'|'||
       ROUND(NVL(SUM(p.pga_alloc_mem),0)/1048576)||'|'||ROUND((SYSDATE - MIN(s.logon_time))*86400)||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= __INACT_SEC__ AND s.taddr IS NULL THEN 1 ELSE 0 END)
  FROM v$session s, v$process p
 WHERE s.paddr = p.addr(+) AND s.type = 'USER'
 GROUP BY s.username;
SELECT '@@INA|'||NVL(s.username,'-')||'|'||TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/')||'|'||
       TRANSLATE(SUBSTR(NVL(s.program,'-'),1,48),'|','/')||'|'||SUM(DECODE(s.status,'INACTIVE',1,0))||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= __INACT_SEC__ THEN 1 ELSE 0 END)||'|'||
       NVL(MAX(CASE WHEN s.status = 'INACTIVE' THEN s.last_call_et END),0)||'|'||
       ROUND(NVL(SUM(p.pga_alloc_mem),0)/1048576)||'|'||SUM(CASE WHEN s.taddr IS NOT NULL THEN 1 ELSE 0 END)||'|'||
       ROUND((SYSDATE - MIN(s.logon_time))*86400)||'|'||COUNT(*)||'|'||SUM(DECODE(s.status,'ACTIVE',1,0))||'|'||
       SUM(CASE WHEN s.logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= __INACT_SEC__ AND s.taddr IS NULL THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= 300 AND s.taddr IS NULL THEN 1 ELSE 0 END)||'|'||
       SUM(CASE WHEN s.status = 'INACTIVE' AND s.last_call_et >= 900 AND s.taddr IS NULL THEN 1 ELSE 0 END)
  FROM v$session s, v$process p
 WHERE s.paddr = p.addr(+) AND s.type = 'USER'
 GROUP BY s.username, s.machine, s.program;
SELECT '@@INAT|'||x.sid||'|'||x.serial#||'|'||x.un||'|'||x.mach||'|'||x.prog||'|'||x.lce||'|'||x.lage||'|'||x.tx||'|'||x.pga||'|'||x.prev||'|'||
       x.cmd||'|'||x.txage||'|'||x.ublk||'|'||
       (SELECT COUNT(*) FROM v$session w WHERE w.final_blocking_session = x.sid AND w.final_blocking_session_status = 'VALID')
  FROM (SELECT s.sid, s.serial#, NVL(s.username,'-') un, TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/') mach,
               TRANSLATE(SUBSTR(NVL(s.program,'-'),1,48),'|','/') prog, s.last_call_et lce,
               ROUND((SYSDATE - s.logon_time)*86400) lage, CASE WHEN s.taddr IS NULL THEN 'NO' ELSE 'SI' END tx,
               ROUND(NVL(p.pga_alloc_mem,0)/1048576) pga, NVL(s.prev_sql_id,'-') prev,
               DECODE(s.command,0,'-',2,'INSERT',3,'SELECT',6,'UPDATE',7,'DELETE',189,'MERGE',47,'PL/SQL',170,'CALL',
                      44,'COMMIT',45,'ROLLBACK',26,'LOCK','OTRA('||s.command||')') cmd,
               ROUND((SYSDATE - t.start_date)*86400) txage, t.used_ublk ublk
          FROM v$session s, v$process p, v$transaction t
         WHERE s.paddr = p.addr(+) AND s.taddr = t.addr(+) AND s.type = 'USER' AND s.status = 'INACTIVE'
         ORDER BY s.last_call_et DESC) x
 WHERE ROWNUM <= 10;
SELECT '@@KV|SES_ACTIVE|'||COUNT(*) FROM v$session WHERE type = 'USER' AND status = 'ACTIVE';
SELECT * FROM (
 SELECT '@@ACT|'||s.sid||'|'||s.serial#||'|'||p.spid||'|'||NVL(s.username,'-')||'|'||NVL(s.sql_id,'-')||'|'||
        CASE WHEN s.state='WAITING' THEN s.event ELSE 'ON CPU' END||'|'||
        CASE WHEN s.state='WAITING' THEN s.wait_class ELSE 'CPU' END||'|'||s.last_call_et||'|'||
        ROUND(CASE WHEN s.state='WAITING' THEN s.wait_time_micro ELSE s.time_since_last_wait_micro END/1000000)||'|'||
        TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/')||'|'||TRANSLATE(SUBSTR(NVL(s.module,s.program),1,48),'|','/')||'|'||
        s.final_blocking_instance||'|'||s.final_blocking_session
   FROM v$session s, v$process p
  WHERE s.paddr = p.addr(+) AND s.status = 'ACTIVE' AND s.type = 'USER'
    AND (s.state <> 'WAITING' OR s.wait_class <> 'Idle')
    AND s.sid <> TO_NUMBER(SYS_CONTEXT('USERENV','SID'))
  ORDER BY s.last_call_et DESC)
 WHERE ROWNUM <= 25;
SELECT '@@RL|'||resource_name||'|'||current_utilization||'|'||max_utilization||'|'||TRIM(limit_value)
  FROM v$resource_limit WHERE resource_name IN ('processes','sessions','parallel_max_servers');
SELECT '@@KV|SGA_BYTES|'||SUM(value) FROM v$sga;
SELECT '@@PGA|'||name||'|'||value FROM v$pgastat
 WHERE name IN ('total PGA allocated','total PGA inuse','maximum PGA allocated','total freeable PGA memory',
                'over allocation count','aggregate PGA target parameter');
SELECT '@@PGAG|'||NVL(s.status,'SIN SESION')||'|'||COUNT(*)||'|'||ROUND(SUM(p.pga_alloc_mem)/1048576)||'|'||ROUND(SUM(p.pga_used_mem)/1048576)
  FROM v$process p, v$session s WHERE s.paddr(+) = p.addr GROUP BY s.status;
SELECT * FROM (
 SELECT '@@PGAT|'||p.spid||'|'||s.sid||'|'||NVL(s.username,'('||NVL(REGEXP_SUBSTR(p.program,'\(([^()]+)\)\s*$',1,1,NULL,1),'?')||')')||'|'||
        NVL(s.status,'-')||'|'||ROUND(p.pga_alloc_mem/1048576,1)||'|'||ROUND(p.pga_used_mem/1048576,1)||'|'||
        ROUND(p.pga_freeable_mem/1048576,1)||'|'||s.last_call_et||'|'||TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/')||'|'||
        NVL(s.sql_id,NVL(s.prev_sql_id,'-'))
   FROM v$process p, v$session s WHERE s.paddr(+) = p.addr ORDER BY p.pga_alloc_mem DESC)
 WHERE ROWNUM <= 8;
SELECT '@@KV|TEMP_SIZE_MB|'||ROUND(NVL(SUM(bytes),0)/1048576) FROM v$tempfile;
SELECT '@@KV|TEMP_USED_MB|'||ROUND(NVL(SUM(u.blocks*x.bs),0)/1048576)
  FROM v$tempseg_usage u, (SELECT TO_NUMBER(value) bs FROM v$parameter WHERE name = 'db_block_size') x;
SELECT * FROM (
 SELECT '@@TMP|'||s.sid||'|'||NVL(s.username,'-')||'|'||NVL(u.sql_id,'-')||'|'||u.segtype||'|'||ROUND(SUM(u.blocks*x.bs)/1048576)
   FROM v$tempseg_usage u, v$session s, (SELECT TO_NUMBER(value) bs FROM v$parameter WHERE name = 'db_block_size') x
  WHERE s.saddr = u.session_addr
  GROUP BY s.sid, s.username, u.sql_id, u.segtype ORDER BY SUM(u.blocks) DESC)
 WHERE ROWNUM <= 5;
SELECT '@@FRA|'||name||'|'||ROUND(space_limit/1073741824,1)||'|'||ROUND(space_used/1073741824,1)||'|'||ROUND(space_reclaimable/1073741824,1)
  FROM v$recovery_file_dest WHERE space_limit > 0;
SELECT '@@ASMDG|'||name||'|'||type||'|'||total_mb||'|'||free_mb||'|'||usable_file_mb FROM v$asm_diskgroup_stat;
SELECT '@@ASMDISK|'||d.path||'|'||g.name FROM v$asm_disk_stat d, v$asm_diskgroup_stat g WHERE d.group_number = g.group_number;
SELECT '@@KV|LOGSW_1H|'||COUNT(*) FROM v$log_history
 WHERE first_time > SYSDATE - 1/24 AND thread# = (SELECT thread# FROM v$instance);
SELECT '@@KV|REDO_MB|'||ROUND(MAX(bytes)/1048576) FROM v$log;
SELECT * FROM (
 SELECT '@@LOP|'||sid||'|'||NVL(username,'-')||'|'||TRANSLATE(SUBSTR(opname,1,40),'|','/')||'|'||
        TRANSLATE(SUBSTR(NVL(target,NVL(target_desc,'-')),1,40),'|','/')||'|'||ROUND(sofar/totalwork*100,1)||'|'||
        elapsed_seconds||'|'||NVL(time_remaining,0)||'|'||NVL(sql_id,'-')
   FROM v$session_longops
  WHERE totalwork > 0 AND sofar < totalwork AND last_update_time > SYSDATE - 5/1440
  ORDER BY elapsed_seconds DESC)
 WHERE ROWNUM <= 8;
SELECT '@@KV|RMAN_SES|'||COUNT(*) FROM v$session
 WHERE status = 'ACTIVE' AND (LOWER(program) LIKE 'rman%' OR client_info LIKE 'rman channel%');
SELECT '@@JOB|'||owner||'|'||job_name||'|'||NVL(TO_CHAR(session_id),'-')||'|'||NVL(TO_CHAR(running_instance),'-')||'|'||
       ROUND(EXTRACT(DAY FROM elapsed_time)*86400+EXTRACT(HOUR FROM elapsed_time)*3600+EXTRACT(MINUTE FROM elapsed_time)*60+EXTRACT(SECOND FROM elapsed_time))
  FROM dba_scheduler_running_jobs WHERE ROWNUM <= 12;
SELECT '@@DP|'||owner_name||'|'||job_name||'|'||operation||'|'||job_mode||'|'||state||'|'||degree
  FROM dba_datapump_jobs WHERE state IN ('EXECUTING','DEFINING');
SELECT '@@KV|DIAG_TRACE|'||value FROM v$diag_info WHERE name = 'Diag Trace';
SELECT '@@BLK|'||w.fbi||'|'||w.fbs||'|'||w.nw||'|'||w.mx||'|'||w.ev||'|'||NVL(b.username,'-')||'|'||NVL(b.status,'-')||'|'||
       NVL(b.sql_id,'-')||'|'||NVL(b.prev_sql_id,'-')||'|'||b.last_call_et||'|'||
       CASE WHEN b.sid IS NULL THEN '-' WHEN b.state='WAITING' THEN b.event ELSE 'ON CPU' END||'|'||
       TRANSLATE(SUBSTR(NVL(b.machine,'-'),1,64),'|','/')||'|'||TRANSLATE(SUBSTR(NVL(b.module,NVL(b.program,'-')),1,48),'|','/')||'|'||b.serial#
  FROM (SELECT final_blocking_instance fbi, final_blocking_session fbs, COUNT(*) nw,
               ROUND(MAX(wait_time_micro)/1000000) mx, MAX(event) ev
          FROM v$session
         WHERE final_blocking_session_status = 'VALID' AND state = 'WAITING' AND wait_class <> 'Idle'
         GROUP BY final_blocking_instance, final_blocking_session) w,
       gv$session b
 WHERE b.inst_id(+) = w.fbi AND b.sid(+) = w.fbs
 ORDER BY w.nw DESC;
EXIT
EOSQL
}

# ---------- Coleccion 2: cruce PID -> sesion e historia ASH (opcional)
gen_c2() {  # lista_pids usar_ash
  echo "$SQLHDR"
  sed "s/__PIDS__/$1/" <<'EOSQL'
SELECT '@@XR|'||p.spid||'|'||s.sid||'|'||s.serial#||'|'||
       NVL(s.username,'('||NVL(REGEXP_SUBSTR(p.program,'\(([^()]+)\)\s*$',1,1,NULL,1),'?')||')')||'|'||NVL(s.status,'-')||'|'||
       CASE WHEN s.sid IS NULL THEN '-' WHEN s.state='WAITING' THEN s.event ELSE 'ON CPU' END||'|'||
       NVL(s.sql_id,'-')||'|'||s.last_call_et||'|'||
       TRANSLATE(SUBSTR(NVL(s.machine,'-'),1,64),'|','/')||'|'||TRANSLATE(SUBSTR(NVL(s.module,'-'),1,48),'|','/')||'|'||
       TRANSLATE(SUBSTR(NVL(s.program,NVL(p.program,'-')),1,48),'|','/')||'|'||NVL(s.prev_sql_id,'-')||'|'||
       (SELECT TRANSLATE(SUBSTR(q.sql_text,1,150),'|'||CHR(10)||CHR(13)||CHR(9),'/   ')
          FROM v$sqlstats q WHERE q.sql_id = NVL(s.sql_id,s.prev_sql_id) AND ROWNUM = 1)
  FROM v$process p, v$session s
 WHERE s.paddr(+) = p.addr
   AND p.spid IN (__PIDS__);
EOSQL
  if [ "$2" = 1 ]; then
    sed "s/__ASHMIN__/$ASH_MIN/g" <<'EOSQL'
SELECT '@@KV|ASH_N|'||COUNT(*) FROM v$active_session_history
 WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE');
SELECT '@@KV|ASH_SECS|'||ROUND(LEAST(__ASHMIN__*60, (SYSDATE - CAST(MIN(sample_time) AS DATE))*86400))
  FROM v$active_session_history;
SELECT '@@ASHTL|'||TO_CHAR(m,'HH24:MI')||'|'||
       ROUND((LEAST(SYSDATE, m + 1/1440) - GREATEST(m, SYSDATE - __ASHMIN__/1440))*86400)||'|'||
       tot||'|'||cpu||'|'||io||'|'||conc||'|'||appl||'|'||clu||'|'||cmt||'|'||sch||'|'||cfg
  FROM (SELECT TRUNC(CAST(sample_time AS DATE),'MI') m, COUNT(*) tot,
               SUM(DECODE(session_state,'ON CPU',1,0)) cpu,
               SUM(CASE WHEN wait_class IN ('User I/O','System I/O') THEN 1 ELSE 0 END) io,
               SUM(DECODE(wait_class,'Concurrency',1,0)) conc,
               SUM(DECODE(wait_class,'Application',1,0)) appl,
               SUM(DECODE(wait_class,'Cluster',1,0)) clu,
               SUM(DECODE(wait_class,'Commit',1,0)) cmt,
               SUM(DECODE(wait_class,'Scheduler',1,0)) sch,
               SUM(DECODE(wait_class,'Configuration',1,0)) cfg
          FROM v$active_session_history
         WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE')
         GROUP BY TRUNC(CAST(sample_time AS DATE),'MI'))
 ORDER BY m;
SELECT '@@ASHSQL|'||x.sql_id||'|'||x.n||'|'||x.nphv||'|'||x.nses||'|'||x.ev||'|'||x.ncpu||'|'||x.ori||'|'||x.modl||'|'||
       (SELECT TRANSLATE(SUBSTR(q.sql_text,1,150),'|'||CHR(10)||CHR(13)||CHR(9),'/   ')
          FROM v$sqlstats q WHERE q.sql_id = x.sql_id AND ROWNUM = 1)
  FROM (SELECT sql_id, COUNT(*) n, COUNT(DISTINCT sql_plan_hash_value) nphv,
               COUNT(DISTINCT session_id||','||session_serial#) nses,
               STATS_MODE(DECODE(session_state,'ON CPU','ON CPU',event)) ev,
               SUM(DECODE(session_state,'ON CPU',1,0)) ncpu,
               STATS_MODE(TRANSLATE(SUBSTR(NVL(machine,'-'),1,64),'|','/')) ori,
               STATS_MODE(TRANSLATE(SUBSTR(NVL(module,'-'),1,40),'|','/')) modl
          FROM v$active_session_history
         WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE') AND sql_id IS NOT NULL
         GROUP BY sql_id ORDER BY COUNT(*) DESC) x
 WHERE ROWNUM <= 10;
SELECT * FROM (
 SELECT '@@ASHEVT|'||DECODE(session_state,'ON CPU','ON CPU',event)||'|'||DECODE(session_state,'ON CPU','CPU',wait_class)||'|'||COUNT(*)
   FROM v$active_session_history
  WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE')
  GROUP BY DECODE(session_state,'ON CPU','ON CPU',event), DECODE(session_state,'ON CPU','CPU',wait_class)
  ORDER BY COUNT(*) DESC)
 WHERE ROWNUM <= 10;
SELECT * FROM (
 SELECT '@@ASHORI|'||ori||'|'||modl||'|'||COUNT(*)
   FROM (SELECT TRANSLATE(SUBSTR(NVL(machine,'-'),1,64),'|','/') ori, TRANSLATE(SUBSTR(NVL(module,'-'),1,40),'|','/') modl
           FROM v$active_session_history
          WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE'))
  GROUP BY ori, modl ORDER BY COUNT(*) DESC)
 WHERE ROWNUM <= 60;
SELECT * FROM (
 SELECT '@@ASHBLK|'||blocking_inst_id||'|'||blocking_session||'|'||blocking_session_serial#||'|'||COUNT(*)||'|'||STATS_MODE(event)
   FROM v$active_session_history
  WHERE sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(__ASHMIN__,'MINUTE')
    AND blocking_session IS NOT NULL AND blocking_session_status = 'VALID'
    AND (event LIKE 'enq:%' OR event LIKE 'library cache%' OR event LIKE 'row cache%' OR event LIKE 'cursor: pin S wait on X')
  GROUP BY blocking_inst_id, blocking_session, blocking_session_serial#
  ORDER BY COUNT(*) DESC)
 WHERE ROWNUM <= 5;
EOSQL
  fi
  echo "EXIT"
}

db_prepare() {
  local t s pid owner oh
  detect_instances
  while IFS='|' read -r t s pid owner; do
    [ "$t" = "BD" ] || continue
    if [ -n "$ONLY_SID" ] && [ "$(echo "$s" | tr '[:upper:]' '[:lower:]')" != "$(echo "$ONLY_SID" | tr '[:upper:]' '[:lower:]')" ]; then continue; fi
    oh=$(find_oh "$s" "$pid")
    DB_SIDS+=("$s"); DB_OH[$s]=$oh; DB_OWNER[$s]=$owner; DB_PMON[$s]=$pid
  done < "$TMPD/instances"
  if [ -n "$ONLY_SID" ] && [ "${#DB_SIDS[@]}" -eq 0 ]; then
    add_find 2 "La instancia '$ONLY_SID' (-s) no esta corriendo en este servidor (no hay proceso ora_pmon_$ONLY_SID)."
  fi
}

# Lista de PIDs (entre comillas) de la instancia para el cruce SO -> BD
db_pidlist() {
  local sl
  sl=$(echo "$1" | tr '[:upper:]' '[:lower:]')
  {
    awk -F'|' -v s="$sl" '($3=="DBFG"||$3=="DBBG") && tolower($4)==s && $6>0' "$TMPD/procs" | sort -t'|' -k6,6nr | head -20 | cut -d'|' -f1
    awk -F'|' -v s="$sl" '($3=="DBFG"||$3=="DBBG") && tolower($4)==s && ($5=="D" || $7+$8>0)' "$TMPD/procs" | sort -t'|' -k7,7nr | head -8 | cut -d'|' -f1
  } | sort -u | awk 'BEGIN{ORS=""} {printf "%s'"'"'%s'"'"'", (NR>1?",":""), $1} END{if (NR==0) printf "'"'"'-1'"'"'"}'
}

db_load() {  # carga @@KV, @@PAR, @@LP, @@PGA, @@RL en DKV
  local sid=$1 tag a b c
  while IFS='|' read -r tag a b c; do
    case "$tag" in
      @@KV)  DKV["$sid|$a"]=$b ;;
      @@PAR) DKV["$sid|P:$a"]=$b ;;
      @@LP)  DKV["$sid|LP:$a"]=$b ;;
      @@PGA) DKV["$sid|PGA:$a"]=$b ;;
      @@RL)  DKV["$sid|RL:$a"]="$b|$c" ;;
    esac
  done < <(grep -E '^@@(KV|PAR|LP|PGA|RL)\|' "$TMPD/db_$sid.dat")
  # textos SQL (sql_id|texto)
  {
    grep '^@@TXT|' "$TMPD/db_$sid.dat" | cut -d'|' -f2,3
    grep '^@@SQLD|' "$TMPD/db_$sid.dat" | awk -F'|' '{print $2 "|" $11}'
    grep '^@@ASHSQL|' "$TMPD/db_$sid.dat" | awk -F'|' '{print $2 "|" $NF}'
    grep '^@@XR|' "$TMPD/db_$sid.dat" | awk -F'|' '{id=($8!="-") ? $8 : $13; print id "|" $NF}'
  } | awk -F'|' '{ t=$2; gsub(/[ \t]+/," ",t); sub(/^ /,"",t); if ($1!="" && $1!="-" && t!="" && !($1 in s)) { s[$1]=1; print $1 "|" t } }' > "$TMPD/txt_$sid"
}
# Mapa dispositivo -> diskgroup ASM (para nombrar los discos en [4])
build_asmmap() {
  local path dg f mm mj mn dev
  : > "$TMPD/asmmap"
  while IFS='|' read -r _ path dg; do
    case "$path" in
      AFD:*)  f="/dev/oracleafd/disks/${path#AFD:}"; [ -f "$f" ] && f=$(head -1 "$f" 2>/dev/null) ;;
      ORCL:*) f="/dev/oracleasm/disks/${path#ORCL:}" ;;
      *)      f=$path ;;
    esac
    mm=$(stat -L -c '%t %T' "$f" 2>/dev/null) || continue
    mj=$((16#${mm% *})); mn=$((16#${mm#* }))
    dev=$(awk -v a="$mj" -v b="$mn" '$1==a && $2==b {print $3; exit}' /proc/diskstats)
    [ -z "$dev" ] && continue
    case "$dev" in nvme*p[0-9]*) dev=${dev%p[0-9]*} ;; sd*[0-9]|vd*[0-9]|xvd*[0-9]) dev=${dev%%[0-9]*} ;; esac
    echo "$dev|ASM $dg" >> "$TMPD/asmmap"
  done < <(cat "$TMPD"/db_*.dat 2>/dev/null | grep '^@@ASMDISK|')
  sort -u "$TMPD/asmmap" -o "$TMPD/asmmap"
}

# Evaluacion de HugePages para la SGA de una instancia (solo calcula y explica; no cambia nada)
# MOS 361323.1 (que es), 401749.1 (hugepages_settings.sh), 361468.1 (Oracle Linux), 749851.1 (AMM),
#     1557478.1 (THP), 1392497.1 (USE_LARGE_PAGES)
hp_eval() {
  local sid=$1 sga sgag hs need needg ram pgal pgat pgar resv rest ml mlb pt pta free nproc mt v adj="" s ninst
  sga=$(dk "$sid" SGA_BYTES); sgag=$(div "$sga" 1073741824 1)
  hs=${OS[HP_SIZE_KB]:-2048}; [ "$hs" -gt 0 ] 2>/dev/null || hs=2048
  need=$(awk -v s="${sga:-0}" -v h="$hs" 'BEGIN{ p=s/(h*1024); n=int(p); if (n<p) n++; printf "%d", n + int(n*0.005) + 2 }')
  needg=$(awk -v n="$need" -v h="$hs" 'BEGIN{printf "%.1f", n*h/1048576}')
  ram=$(div "${OS[MEM_TOTAL_MB]}" 1024 1)
  pgal=$(dk "$sid" P:pga_aggregate_limit); pgat=$(dk "$sid" P:pga_aggregate_target); mt=$(dk "$sid" P:memory_target)
  pgar=$(awk -v l="${pgal:-0}" -v t="${pgat:-0}" 'BEGIN{ v=(l+0>0) ? l : t*2; printf "%.1f", v/1073741824 }')
  resv=$(awk -v r="$ram" 'BEGIN{ v=r*0.1; if (v<4) v=4; printf "%.1f", v }')
  rest=$(awk -v r="$ram" -v n="$needg" -v p="$pgar" -v o="$resv" 'BEGIN{printf "%.1f", r-n-p-o}')
  ml=$(awk '/^Max locked memory/ {print $4}' "/proc/${DB_PMON[$sid]}/limits" 2>/dev/null)
  pt=$(div "${OS[PAGETABLES_MB]:-0}" 1024 1)
  IFS='|' read -r nproc _ <<< "$(dk "$sid" RL:processes)"; case "$nproc" in ''|*[!0-9]*) nproc=200 ;; esac
  pta=$(awk -v n="$nproc" -v s="${sga:-0}" -v h="$hs" 'BEGIN{ printf "%.1f", n*(s/(h*1024))*8/1073741824 + 0.05 }')
  free=$(awk -v a="$pt" -v b="$pta" 'BEGIN{ v=a-b; if (v<0) v=0; printf "%.1f", v }')
  ninst=$(awk -F'|' 'END{print NR}' "$TMPD/instances" 2>/dev/null)
  DKV["$sid|V:HP_NEED"]=$need; DKV["$sid|V:HP_NEEDG"]=$needg; DKV["$sid|V:HP_FREEG"]=$free

  echo
  printf '   %sEVALUACION DE HUGEPAGES%s  (la SGA de %s GB usa paginas normales de 4 KB)\n' "$cB" "$cN" "$sgag"
  wrapp "     Hoy          : " "                    " "PageTables = $pt GB. Es la memoria que Linux gasta en 'indices' (tablas de paginas) para que CADA proceso conectado vea la SGA: a mas sesiones, mas memoria."
  wrapp "     Con HugePages: " "                    " "~$pta GB de tablas para la SGA -> libera hasta ~$free GB de RAM, la SGA queda fija en memoria (nunca va a swap) y baja la CPU del kernel (kswapd, sistema)."
  printf '     %-10s %-58s %s\n' "" "REQUISITO" "NOTA ORACLE (MOS)"
  if [ -n "$mt" ] && [ "$mt" != 0 ]; then
    printf '     %s %-58s %s\n' "$(sevtag 3)" "Sin AMM: hoy memory_target=$(div "$mt" 1073741824 1) GB (AMM no admite HugePages)" "749851.1"
    v="NO VIABLE TODAVIA: primero pasar de AMM a ASMM (memory_target=0, sga_target + pga_aggregate_target)"; s=2
  else
    printf '     %s %-58s %s\n' "$(sevtag 0)" "Sin AMM (memory_target=0)" "749851.1"
  fi
  case "${OS[THP]}" in
    never) printf '     %s %-58s %s\n' "$(sevtag 0)" "Transparent HugePages = never" "1557478.1" ;;
    always) printf '     %s %-58s %s\n' "$(sevtag 2)" "Transparent HugePages = always (deshabilitar: 'never')" "1557478.1"; adj="$adj, deshabilitar THP" ;;
    *) printf '     %s %-58s %s\n' "$(sevtag 1)" "Transparent HugePages = ${OS[THP]} (Oracle recomienda 'never')" "1557478.1" ;;
  esac
  if [ "$ml" = unlimited ]; then
    printf '     %s %-58s %s\n' "$(sevtag 0)" "memlock del dueno de la BD: unlimited" "361468.1"
  elif [ -n "$ml" ]; then
    mlb=$(div "$ml" 1073741824 1)
    if fge "$ml" "$(awk -v n="$need" -v h="$hs" 'BEGIN{printf "%.0f", n*h*1024}')"; then
      printf '     %s %-58s %s\n' "$(sevtag 0)" "memlock del dueno de la BD: $mlb GB (>= $needg GB)" "361468.1"
    else
      printf '     %s %-58s %s\n' "$(sevtag 2)" "memlock del dueno de la BD: $(awk -v b="$ml" 'BEGIN{ if (b<1048576) printf "%d KB", b/1024; else if (b<1073741824) printf "%d MB", b/1048576; else printf "%.1f GB", b/1073741824 }') (debe ser >= $needg GB)" "361468.1 -> limits.conf"
      adj="$adj, subir memlock en /etc/security/limits.conf"
    fi
  else
    printf '     %s %-58s %s\n' "$(sevtag 1)" "memlock: no se pudo leer (verificar 'ulimit -l' como oracle)" "361468.1"
  fi
  if fge "$rest" 0; then
    printf '     %s %-58s\n' "$(sevtag 0)" "RAM $ram GB = HugePages $needg + PGA $pgar + SO $resv + libre $rest GB"
  else
    printf '     %s %-58s\n' "$(sevtag 2)" "RAM $ram GB < HugePages $needg + PGA $pgar + SO $resv GB (faltan $(awk -v r="$rest" 'BEGIN{printf "%.1f", -r}') GB)"
    [ -z "$v" ] && { v="REVISAR MEMORIA: la RAM no alcanza para SGA en HugePages + limite de PGA + SO; ajustar PGA/SGA antes"; s=2; }
  fi
  printf '     %s %-58s %s\n' "$(sevtag 1)" "Requiere reiniciar la instancia (ventana) y use_large_pages=ONLY" "1392497.1"
  [ "${ninst:-1}" -gt 1 ] && printf '     %s %-58s\n' "$(sevtag 1)" "Hay $ninst instancias en el servidor: sumar todas las SGA (y ASM)"
  wrapp "     Calculo      : " "                    " "vm.nr_hugepages ~ $need paginas de $((hs / 1024)) MB ($needg GB) para esta SGA. El valor exacto (todas las instancias arriba) lo da hugepages_settings.sh, MOS 401749.1."
  if [ -z "$v" ]; then
    if fge "$sgag" 8 || fge "$pt" 1; then v="VIABLE Y RECOMENDADO"; s=1; else v="VIABLE (beneficio bajo: SGA pequena)"; s=1; fi
    [ -n "$adj" ] && v="$v - antes: ${adj#, }"
  fi
  DKV["$sid|V:HP_VERDICT"]=$v
  printf '     %sVEREDICTO    : %s%s\n' "$cB" "$v" "$cN"
}

sqltxt() { awk -F'|' -v id="$2" '$1==id {print $2; exit}' "$TMPD/txt_$1"; }
evlat() { awk -v w="$(dk "$1" "LP:EW:$2")" -v t="$(dk "$1" "LP:ET:$2")" 'BEGIN{ if (w+0>=10) printf "%.1f", t/w/1000 }'; }   # ms promedio en la ventana
lpr() { awk -v v="$(dk "$1" "LP:$2")" -v s="$(dk "$1" SECS)" -v d="${3:-1}" 'BEGIN{ if (s+0<=0) s=1; printf "%.2f", (v+0)/s/d }'; }

stackbar() {  # "C:x I:y ..." cpu_count escala ancho
  awk -v spec="$1" -v cpus="$2" -v mx="$3" -v w="${4:-60}" 'BEGIN{
    if (mx<=0) mx=1; n=split(spec,p," "); s=""
    for (i=1;i<=n;i++) { split(p[i],q,":"); k=int(q[2]*w/mx+0.5); for (j=0;j<k;j++) s=s q[1] }
    pos=int(cpus*w/mx+0.5); if (pos<1) pos=1
    if (length(s) < pos) { while (length(s) < pos-1) s=s " "; s=s "|" } else s=substr(s,1,pos-1) "|" substr(s,pos)
    printf "%s", s }'
}

# Lee el alert log (ultimos 60 min, en la zona horaria del propio alert) y deja el resumen en $TMPD/alert_<sid>
# y el detalle de los KILL SESSION (motivo y proceso solicitante) en $TMPD/akill_<sid>.
alert_scan() {
  local sid=$1 inst trace alert off tzs since
  inst=$(dk "$sid" INSTANCE); trace=$(dk "$sid" DIAG_TRACE); alert="$trace/alert_${inst}.log"
  DKV["$sid|V:ALERT_FILE"]=$alert; : > "$TMPD/alert_$sid"; : > "$TMPD/akill_$sid"
  [ -r "$alert" ] || { DKV["$sid|V:ALERT_OK"]=0; return 0; }
  DKV["$sid|V:ALERT_OK"]=1
  off=$(tail -n 300 "$alert" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+[+-][0-9]{2}:[0-9]{2}' | tail -1 | grep -oE '[+-][0-9]{2}:[0-9]{2}$')
  if [ -n "$off" ]; then
    case "$off" in -*) tzs="UTC+${off#-}" ;; *) tzs="UTC-${off#+}" ;; esac
    since=$(TZ=$tzs date -d '-60 min' +%Y-%m-%dT%H:%M:%S 2>/dev/null)
  else
    since=$(date -d '-60 min' +%Y-%m-%dT%H:%M:%S 2>/dev/null)
  fi
  tail -n 40000 "$alert" 2>/dev/null | awk -v since="$since" -v kf="$TMPD/akill_$sid" '
    /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:/ { ts=substr($0,1,19); ink=0; next }
    /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun) [A-Z][a-z][a-z] / { ts=$0; old=1; ink=0; next }
    { if (since!="" && ts!="" && !old && ts<since) next
      if (ink && $0 ~ /^ *Reason *= /) { r=$0; sub(/^ *Reason *= */,"",r); kr[r]++; next }
      if (ink && $0 ~ /^ *Requestor *= / && match($0,/ospid = [0-9]+/)) { kq[substr($0,RSTART+8,RLENGTH-8)]++; next }
      k=""
      if (match($0,/ORA-[0-9][0-9][0-9][0-9][0-9]*/) && substr($0,RSTART,RLENGTH) !~ /^ORA-0+$/) k=substr($0,RSTART,RLENGTH)
      else if ($0 ~ /KILL SESSION for sid/) { k="KILL SESSION"; ink=1 }
      else if ($0 ~ /Checkpoint not complete/) k="Checkpoint not complete"
      else if ($0 ~ /cannot allocate new log/) k="cannot allocate new log"
      else if (match($0,/TNS-[0-9]+/)) k=substr($0,RSTART,RLENGTH)
      if (k=="") next
      n[k]++; last[k]=ts; msg[k]=$0 }
    END { for (k in n) printf "%s|%d|%s|%s\n", k, n[k], substr(last[k],12,8), substr(msg[k],1,90)
          for (r in kr) printf "KR|%s|%d\n", r, kr[r] > kf
          for (q in kq) printf "KQ|%s|%d\n", q, kq[q] > kf }' | sort -t'|' -k2,2nr | head -8 > "$TMPD/alert_$sid"
  DKV["$sid|V:NKILL"]=$(awk -F'|' '$1=="KILL SESSION" {print $2}' "$TMPD/alert_$sid")
  DKV["$sid|V:ORA20"]=$(awk -F'|' '$1=="ORA-00020" {print $2}' "$TMPD/alert_$sid")
  DKV["$sid|V:ORA20_T"]=$(awk -F'|' '$1=="ORA-00020" {print $3}' "$TMPD/alert_$sid")
  if [ -s "$TMPD/akill_$sid" ]; then
    DKV["$sid|V:KILL_REASON"]=$(grep '^KR|' "$TMPD/akill_$sid" | sort -t'|' -k3,3nr | head -2 | awk -F'|' '{printf "%s%s x%s", (NR>1 ? ", " : ""), $2, $3}')
    DKV["$sid|V:KILL_REQ_N"]=$(grep -c '^KQ|' "$TMPD/akill_$sid")
    DKV["$sid|V:KILL_REQ_TOP"]=$(grep '^KQ|' "$TMPD/akill_$sid" | sort -t'|' -k3,3nr | head -1 | awk -F'|' '{print $2 "|" $3}')
  fi
  return 0
}

# BD-6b: conexiones y limite de procesos (cada sesion dedicada = 1 proceso de Linux)
render_conn() {
  local sid=$1 dat="$TMPD/db_$1.dat" hostn inst rl cur mxu lim p pmx sv w nu na ni nold ntx npga nkb p0 p1 dp eta
  hostn=$(dk "$sid" HOST); inst=$(dk "$sid" INSTANCE)
  subsec "BD-6b CONEXIONES Y LIMITE DE PROCESOS  (cada sesion dedicada = 1 proceso de Linux)"
  # --- limites (mismo formato que la consulta del DBA sobre v$resource_limit)
  printf '   %-16s %-14s %8s %8s %8s %9s\n' "INSTANCE_NAME" "RESOURCE_NAME" "ACTUAL" "MAXIMO" "LIMITE" "USO_PCT"
  for rl in processes sessions; do
    IFS='|' read -r cur mxu lim <<< "$(dk "$sid" "RL:$rl")"
    [ -z "$cur" ] && continue
    p=$(pctof "$cur" "$lim" 2); pmx=$(pctof "$mxu" "$lim")
    sv=$(sev_hi "$p" "$PROC_WARN" "$PROC_CRIT"); w=""
    if fge "$pmx" 98; then sv=$(maxsev "$sv" 2); w="  <-- YA LLEGO AL LIMITE desde el arranque (maximo $mxu)"; fi
    if [ "$rl" = processes ] && [ -n "$(dk "$sid" V:ORA20)" ]; then sv=3; w="$w | ORA-00020 x$(dk "$sid" V:ORA20) en la ultima hora (ultima $(dk "$sid" V:ORA20_T))"; fi
    printf '   %-16s %-14s %8s %8s %8s %7s %%  %s%s\n' "$inst" "$rl" "$cur" "$mxu" "$lim" "$p" "$(sevtag "$sv")" "$w"
    if [ "$rl" = processes ]; then
      DKV["$sid|V:PROC_CUR"]=$cur; DKV["$sid|V:PROC_LIM"]=$lim; DKV["$sid|V:PROC_MAX"]=$mxu
      DKV["$sid|V:PROC_PCT"]=$(pctof "$cur" "$lim"); DKV["$sid|V:PROC_MAXPCT"]=$pmx; DKV["$sid|V:PROC_SEV"]=$sv
    fi
    if fge "$p" "$PROC_WARN"; then
      add_find "$(sev_hi "$p" "$PROC_WARN" "$PROC_CRIT")" "BD $sid: $rl al $(pctof "$cur" "$lim")% del limite ($cur de $lim): al llegar al 100% las conexiones nuevas fallan (ORA-00020/00018)."
    elif fge "$pmx" 98; then
      add_find 2 "BD $sid: $rl llego a $mxu de $lim ($pmx%) desde el arranque: en ese momento las conexiones nuevas pudieron fallar (ORA-00020/00018)."
    fi
  done
  # --- tendencia: procesos al inicio y al final de la ventana + conexiones recientes que siguen vivas
  p0=$(dk "$sid" PROC_T0); p1=$(dk "$sid" PROC_T1)
  if [ -n "$p0" ] && [ -n "$p1" ]; then
    dp=$((p1 - p0)); eta=""
    if [ "$dp" -ge 2 ] && [ -n "$(dk "$sid" V:PROC_LIM)" ]; then
      eta=$(awk -v l="$(dk "$sid" V:PROC_LIM)" -v c="$p1" -v d="$dp" -v s="$(dk "$sid" SECS)" 'BEGIN{ if (s+0<=0) s=10; m=(l-c)/(d/s)/60; if (m<0) m=0; printf "%.0f", m }')
      eta=" -> si siguiera a este ritmo, el limite se alcanzaria en ~$eta min (estimado con $(div "$(dk "$sid" SECS)" 1 0) s; confirmar con -i 60)"
    fi
    wrapp "   Tendencia: " "      " "$p0 -> $p1 procesos durante la medicion ($( [ "$dp" -ge 0 ] && echo "+")$dp)$eta. Conexiones abiertas en los ultimos 5 / 15 / 60 min que siguen vivas: $(dk "$sid" NEW_5M) / $(dk "$sid" NEW_15M) / $(dk "$sid" NEW_60M). Procesos de sesion con < 60 s en el SO: ${OS[YOUNG_FG]:-0}."
    DKV["$sid|V:PROC_DELTA"]=$dp
  fi
  nkb=$(grep '^@@PGAG|SIN SESION|' "$dat" | cut -d'|' -f3)
  { [ "${nkb:-0}" -gt 20 ] 2>/dev/null || [ "${DKV[$sid|SES_KILLED]:-0}" -gt 0 ] 2>/dev/null; } && \
    printf '   Sesiones marcadas KILLED: %s | procesos sin sesion (pseudo o pendientes de limpieza): %s  <- tambien ocupan cupos de processes\n' "${DKV[$sid|SES_KILLED]:-0}" "${nkb:-0}"

  nu=$(dk "$sid" SES_USER); na=$(dk "$sid" SES_ACTIVE); ni=$(( ${nu:-0} - ${na:-0} )); [ "$ni" -lt 0 ] && ni=0
  if grep -q '^@@INA|' "$dat"; then   # mismo instante para total e inactivas (evita conteos de momentos distintos)
    ni=$(grep '^@@INA|' "$dat" | awk -F'|' '{n+=$5} END{print n+0}')
    nu=$(grep '^@@INA|' "$dat" | awk -F'|' '{n+=$11} END{print n+0}')
    [ "$nu" -lt "$ni" ] && nu=$(( ni + ${na:-0} ))
    DKV["$sid|SES_USER"]=$nu
  fi
  DKV["$sid|V:INA_N"]=$ni
  local hot=0
  { fge "$(dk "$sid" V:PROC_PCT)" "$PROC_WARN" || fge "$(dk "$sid" V:PROC_MAXPCT)" 98 || [ -n "$(dk "$sid" V:ORA20)" ]; } && hot=1
  DKV["$sid|V:PROC_HOT"]=$hot
  if [ "$hot" = 0 ] && ! { [ "$ni" -ge 20 ] && [ "$ni" -gt $(( ${na:-0} * 2 )) ]; }; then
    printf '   Sesiones de usuario: %s (%s trabajando, %s inactivas). Sin presion sobre el limite de procesos.\n' "${nu:-0}" "${na:-0}" "$ni"
    return 0
  fi

  # --- 1) por USUARIO de BD: cuantas, en que estado y que tipo de sentencia
  if [ "$hot" = 1 ] && grep -q '^@@PROCU|' "$dat"; then
    echo
    printf '   %sSESIONES POR USUARIO DE BD (ahora)%s  -  ULTIMA SENTENCIA = lo que ejecuta (ACTIVE) o lo ultimo que ejecuto (INACTIVE)\n' "$cB" "$cN"
    printf '   %-16s %5s %5s %5s %5s %4s %3s %6s %6s %6s %6s %6s %5s %5s %4s %6s\n' "USUARIO" "TOTAL" "ACTIV" "INACT" ">${INACT_MIN}M" "KILL" "TX" "NUEV15" "SELECT" "INSERT" "UPDATE" "DELETE" "MERGE" "PLSQL" "OTRA" "PGA MB"
    grep '^@@PROCU|' "$dat" | cut -d'|' -f2- | sort -t'|' -k2,2nr > "$TMPD/procu_$sid"
    head -12 "$TMPD/procu_$sid" | awk -F'|' '{ printf "   %-16.16s %5d %5d %5d %5d %4d %3s %6d %6d %6d %6d %6d %5d %5d %4d %6d\n", $1, $2, $3, $4, $6, $5, ($7>0 ? $7 : "-"), $8, $9, $10, $11, $12, $13, $14, $15, $16 }'
    awk -F'|' '{ for (i=2;i<=16;i++) t[i]+=$i; n++ } END { if (n>1) printf "   %-16s %5d %5d %5d %5d %4d %3d %6d %6d %6d %6d %6d %5d %5d %4d %6d\n", "TOTAL", t[2], t[3], t[4], t[6], t[5], t[7], t[8], t[9], t[10], t[11], t[12], t[13], t[14], t[15], t[16] }' "$TMPD/procu_$sid"
    [ "$(wc -l < "$TMPD/procu_$sid")" -gt 12 ] && printf '   ... y %s usuarios mas (todos en el archivo de pasos)\n' "$(( $(wc -l < "$TMPD/procu_$sid") - 12 ))"
    DKV["$sid|V:PROCU_TOP"]=$(head -3 "$TMPD/procu_$sid" | awk -F'|' '{printf "%s%s %d", (NR>1 ? " | " : ""), $1, $2}')
  fi

  # --- 2) por APLICACION (usuario + maquina de origen): quien ocupa los cupos y quien esta abriendo conexiones
  if grep -q '^@@INA|' "$dat"; then
    grep '^@@INA|' "$dat" | cut -d'|' -f2- | awk -F'|' -v H="$hostn" "$AWKLIB"'
      { p=$3; sub(/@.*$/,"",p); sub(/ *\(.*$/,"",p); if (p=="") p="-"; k=$1 "|" norm($2) "|" p
        n[k]+=$4; o[k]+=$5; if ($6+0>mx[k]) mx[k]=$6+0; pg[k]+=$7; tx[k]+=$8; if ($9+0>lg[k]) lg[k]=$9+0
        tt[k]+=$10; ac[k]+=$11; nw[k]+=$12; kb[k]+=$13; pd[k]++; k5[k]+=$14; k15[k]+=$15 }
      END { for (k in n) printf "%s|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d\n", k, n[k], o[k], mx[k], tx[k], pg[k], lg[k], tt[k], ac[k], nw[k], kb[k], pd[k], k5[k], k15[k] }' \
      | sort -t'|' -k10,10nr -k4,4nr > "$TMPD/ina_$sid"
    # campos: 1 usuario|2 origen|3 programa|4 inactivas|5 >N min|6 max inactiva|7 tx|8 pga|9 conexion mas antigua (s)
    #         10 total|11 activas|12 nuevas 15m|13 liberables >N|14 pods (maquinas)|15 liberables >5m|16 liberables >15m
    IFS='|' read -r nold ntx npga < <(awk -F'|' '{o+=$5; t+=$7; g+=$8} END{printf "%d|%d|%d\n", o, t, g}' "$TMPD/ina_$sid")
    DKV["$sid|V:INA_OLD"]=$nold; DKV["$sid|V:INA_TX"]=$ntx; DKV["$sid|V:INA_PGA"]=$(div "$npga" 1024 1)
    DKV["$sid|V:INA_TOP"]=$(sort -t'|' -k4,4nr "$TMPD/ina_$sid" | head -1 | awk -F'|' '{printf "%s desde %s con %d", $1, $2, $4}')
    echo
    wrapp "   ${cB}SESIONES INACTIVAS:${cN} " "      " "$ni de $nu sesiones ($(pctof "$ni" "$nu")%) estan conectadas SIN trabajar; $nold llevan mas de $INACT_MIN min inactivas, $ntx sesiones tienen una transaccion abierta (sin COMMIT); en total retienen $(div "$npga" 1024 1) GB de PGA."
    printf '   %sCONEXIONES POR APLICACION%s (pods de Kubernetes agrupados por deployment; X POD = conexiones por pod ~ tamano del pool)\n' "$cB" "$cN"
    printf '   %-14s %-24s %-9s %4s %5s %5s %5s %5s %9s %6s %4s\n' "USUARIO" "APLICACION (origen)" "PROGRAMA" "PODS" "TOTAL" "X POD" "ACTIV" "INACT" "MAS INACT" "NUEV15" "TX"
    head -12 "$TMPD/ina_$sid" | awk -F'|' "$AWKLIB"'{ printf "   %-14.14s %-24.24s %-9.9s %4d %5d %5.1f %5d %5d %9s %6d %4s\n", $1, $2, $3, $14, $10, $10/($14>0 ? $14 : 1), $11, $4, ($4>0 ? hdur($6) : "-"), $12, ($7>0 ? $7 "<" : "-") }'
    [ "$(wc -l < "$TMPD/ina_$sid")" -gt 12 ] && printf '   ... y %s aplicaciones mas (todas en el archivo de pasos)\n' "$(( $(wc -l < "$TMPD/ina_$sid") - 12 ))"
    DKV["$sid|V:NEW15_TOP"]=$(sort -t'|' -k12,12nr "$TMPD/ina_$sid" | awk -F'|' '$12>=5' | head -3 | awk -F'|' '{printf "%s%s %d", (NR>1 ? " | " : ""), $2, $12}')
    # pools grandes y ociosos: varias replicas x muchas conexiones y casi nadie trabajando
    awk -F'|' '$14>=2 && $10>=20 && $10/$14>=5 && $11*10<=$10 { printf "%s|%d|%.0f|%d|%d\n", $2, $14, $10/$14, $10, $11 }' "$TMPD/ina_$sid" | sort -t'|' -k4,4nr | head -5 > "$TMPD/pools_$sid"
    if [ -s "$TMPD/pools_$sid" ]; then
      DKV["$sid|V:POOL_TOP"]=$(awk -F'|' '{printf "%s%s: %d pods x %d = %d sesiones (%d trabajando)", (NR>1 ? "; " : ""), $1, $2, $3, $4, $5}' "$TMPD/pools_$sid")
      DKV["$sid|V:POOL_SES"]=$(awk -F'|' '{s+=$4} END{print s+0}' "$TMPD/pools_$sid")
      wrapp "   ${cY}POOLS GRANDES Y OCIOSOS:${cN} " "      " "${DKV[$sid|V:POOL_TOP]}. Ahi se van $(dk "$sid" V:POOL_SES) procesos: cada pod abre su pool completo aunque no lo use (minimo de conexiones del pool)."
    fi
    # renovacion de conexiones: casi todas las sesiones tienen menos de 1 hora
    local young; young=$(pctof "$(dk "$sid" NEW_60M)" "$nu")
    DKV["$sid|V:YOUNG_PCT"]=$young
    if fge "$young" 70 && [ "${nu:-0}" -ge 100 ]; then
      wrapp "   ${cY}CONEXIONES QUE SE RENUEVAN:${cN} " "      " "el $young% de las sesiones se conecto en la ultima hora ($(dk "$sid" NEW_60M) de $nu). Algo las cierra y las aplicaciones las vuelven a abrir: KILL SESSION (ver BD-10), maxLifetime/idleTimeout del pool o reinicio de pods. Por eso casi no hay inactivas de mas de $INACT_MIN min, y aun asi los procesos siguen altos: lo que fija el numero de procesos es el TAMANO de los pools (PODS x X POD)."
    fi
  fi

  # --- 3) las que mas tiempo llevan inactivas (candidatas a revisar con el cliente)
  if grep -q '^@@INAT|' "$dat"; then
    echo
    echo "   Las que mas tiempo llevan inactivas (candidatas a revisar con el cliente):"
    printf '   %-11s %-13s %-22s %-8s %8s %9s %-17s %5s  %s\n' "SID,SERIAL" "USUARIO" "ORIGEN" "ULT.SENT" "INACTIVA" "CONECTADA" "TX ABIERTA" "BLOQ" "ULTIMO SQL"
    grep '^@@INAT|' "$dat" | cut -d'|' -f2- | awk -F'|' -v H="$hostn" "$AWKLIB"'
      { tx=($8=="SI") ? "SI " ($12!="" ? hdur($12) : "") ($13!="" ? "/" $13 "blq" : "") : "no"
        b=($14+0>0) ? $14 "<--" : "-"
        printf "   %-11s %-13.13s %-22.22s %-8.8s %8s %9s %-17.17s %5s  %s\n", $1 "," $2, $3, norm($4), ($11!="" ? $11 : "?"), hdur($6), hdur($7), tx, b, $10 }'
    DKV["$sid|V:INA_TXOLD"]=$(grep '^@@INAT|' "$dat" | awk -F'|' -v m="$((INACT_MIN * 60))" '$9=="SI" && $7+0>=m {n++} END{print n+0}')
  fi

  # --- 4) que pasaria si se cierran inactivas sin transaccion (decision del cliente): 3 umbrales
  if [ -s "$TMPD/ina_$sid" ] && [ -n "$(dk "$sid" V:PROC_CUR)" ]; then
    local kill_n k5 k15 after ptfree="" lim cur a b
    IFS='|' read -r kill_n k15 k5 < <(awk -F'|' '{a+=$13; b+=$16; c+=$15} END{printf "%d|%d|%d\n", a, b, c}' "$TMPD/ina_$sid")
    cur=$(dk "$sid" V:PROC_CUR); lim=$(dk "$sid" V:PROC_LIM)
    DKV["$sid|V:KILLABLE"]=$kill_n; DKV["$sid|V:KILLABLE15"]=$k15; DKV["$sid|V:KILLABLE5"]=$k5
    after=$(( cur - kill_n )); [ "$after" -lt 0 ] && after=0
    DKV["$sid|V:PROC_AFTER"]=$after; DKV["$sid|V:PROC_AFTER_PCT"]=$(pctof "$after" "$lim")
    DKV["$sid|V:PROC_AFTER15_PCT"]=$(pctof "$(( cur - k15 ))" "$lim"); DKV["$sid|V:PROC_AFTER5_PCT"]=$(pctof "$(( cur - k5 ))" "$lim")
    if [ "${k5:-0}" -gt 0 ]; then
      # sin HugePages cada proceso tiene su propia tabla de paginas de la SGA: menos procesos = menos PageTables
      if [ "${OS[HP_TOTAL]:-0}" = 0 ] && fge "${OS[PAGETABLES_MB]:-0}" 2048; then
        ptfree=$(awk -v pt="${OS[PAGETABLES_MB]}" -v fg="$cur" 'BEGIN{ if (fg+0<=0) fg=1; printf "%.0f", pt/fg }')
        DKV["$sid|V:PT_FREE"]=$(awk -v m="$ptfree" -v k="$kill_n" 'BEGIN{printf "%.1f", m*k/1024}')
      fi
      echo
      printf '   %sSI SE CIERRAN%s sesiones INACTIVE sin transaccion abierta (decision del cliente):\n' "$cB" "$cN"
      printf '   %-28s %18s %22s%s\n' "UMBRAL DE INACTIVIDAD" "PROCESOS LIBERADOS" "PROCESSES QUEDARIA EN" "${ptfree:+   PAGETABLES LIBERADAS}"
      for w in "$INACT_MIN|$kill_n" "15|$k15" "5|$k5"; do
        IFS='|' read -r a b <<< "$w"
        [ "$a" = 15 ] && [ "$INACT_MIN" = 15 ] && continue
        [ "$a" = 5 ] && [ "$INACT_MIN" = 5 ] && continue
        printf '   %-28s %18s %14s (%s%%)%s\n' "mas de $a min" "$b" "$(( cur - b > 0 ? cur - b : 0 ))" "$(pctof "$(( cur - b ))" "$lim")" \
          "${ptfree:+   $(awk -v m="$ptfree" -v k="$b" 'BEGIN{printf "~%.1f GB", m*k/1024}')}"
      done
      [ "$kill_n" -gt 0 ] && wrapp "   Por usuario (mas de $INACT_MIN min): " "      " "$(sort -t'|' -k18,18nr "$TMPD/procu_$sid" 2>/dev/null | awk -F'|' '$18>0' | head -5 | awk -F'|' '{printf "%s%s %d", (NR>1 ? " | " : ""), $1, $18}')."
      [ -n "$ptfree" ] && printf '   (PageTables: sin HugePages cada proceso tiene su propia copia de la tabla de la SGA, ~%s MB por proceso)\n' "$ptfree"
      wrapp "   ${cY}OJO:${cN} " "        " "si son conexiones de un POOL (JDBC/Hikari/WebLogic), la aplicacion las vuelve a abrir en segundos hasta su minimo (ver NUEV15, X POD y los KILL SESSION en BD-10). Cerrar sesiones alivia HOY; la solucion de fondo es el tamano del pool. Los comandos de referencia por usuario quedan en el archivo de pasos (NO se ejecutan); otro umbral: --inactivas N."
    fi
  fi
  tip "Cada sesion dedicada es un proceso de Linux. Al llegar a PROCESSES nadie mas se conecta (ORA-00020), ni el DBA (solo 'sqlplus -prelim')." \
      "NUEV15 = conexiones abiertas en los ultimos 15 min que siguen vivas: muestra QUIEN esta haciendo crecer el numero de procesos." \
      "Para decidir un cierre: excluir sesiones con TX abierta (harian ROLLBACK) y las que BLOQUEAN a otras; preferir que la aplicacion libere (ajustar pool o reiniciar el servicio con menos conexiones)." \
      "Buena practica en la APLICACION: pool con maximo acorde a la BD, idleTimeout < $INACT_MIN min, maxLifetime y cerrar conexiones en 'finally'." \
      "Desde la BD (con autorizacion del cliente): PROFILE con IDLE_TIME o Resource Manager MAX_IDLE_TIME; SQLNET.EXPIRE_TIME detecta clientes caidos."
  local ps pm
  IFS='|' read -r ps _ pm <<< "$(dk "$sid" RL:processes)"
  if [ "${nold:-0}" -ge 50 ]; then
    add_find "$( { fge "$(pctof "${ps:-0}" "${pm:-0}")" "$PROC_WARN" || [ "${DKV[$sid|V:INA_TXOLD]:-0}" -gt 0 ]; } && echo 2 || echo 1)" \
      "BD $sid: $nold sesiones INACTIVE hace mas de $INACT_MIN min ($ni inactivas de $nu; principal: ${DKV[$sid|V:INA_TOP]}). Ocupan procesos y $(div "$npga" 1024 1) GB de PGA: ajustar el pool de conexiones."
  fi
  [ "${DKV[$sid|V:INA_TXOLD]:-0}" -gt 0 ] && add_find 2 "BD $sid: ${DKV[$sid|V:INA_TXOLD]} sesion(es) INACTIVE hace mas de $INACT_MIN min con TRANSACCION ABIERTA: retienen bloqueos y undo (la aplicacion no hizo COMMIT/ROLLBACK)."
  return 0
}

# =============================================================================
#  BASE DE DATOS: PRESENTACION DEL DETALLE (una seccion por instancia)
# =============================================================================
render_db() {
  local sid=$1 dat="$TMPD/db_$1.dat" agg="$TMPD/agg_$1"
  local inst rc ver role omode rac cpuc ncpus secs nsamp sev hostn
  inst=$(dk "$sid" INSTANCE); rc=${DB_RC1[$sid]}

  if [ -z "$inst" ]; then
    section "BASE DE DATOS: $sid" 3
    if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
      printf '   %sLa BD NO RESPONDIO a consultas simples en %s s.%s Posible BD colgada o servidor saturado.\n' "$cR" "$((INTERVAL + SQL_EXTRA))" "$cN"
      add_find 3 "BD $sid: NO respondio en $((INTERVAL + SQL_EXTRA)) s (posible BD colgada o servidor saturado)."
      add_next "BD $sid sin respuesta: conectar con 'sqlplus -prelim / as sysdba' y, si el DBA lo decide, 'oradebug setmypid' + 'oradebug hanganalyze 3' (NO lo ejecuta este script)."
    else
      echo "   No fue posible obtener datos de la BD $sid. Mensajes:"
      grep -E 'ORA-|SP2-|ERROR|sqlplus' "$TMPD/c1_$sid.out" 2>/dev/null | head -8 | sed 's/^/     /'
      local ora; ora=$(grep -oE '(ORA|SP2)-[0-9]+' "$TMPD/c1_$sid.out" 2>/dev/null | head -1)
      DKV["$sid|V:CONN_ERR"]=$ora
      case "$ora" in
        ORA-01031|ORA-01017) add_find 2 "BD $sid: sin privilegios para conectar ($ora). Ejecutar como el usuario dueno del ORACLE_HOME (oracle) o revisar DIAG_CONNECT." ;;
        ORA-01034|ORA-27101) add_find 3 "BD $sid: la instancia no esta disponible ($ora) aunque hay proceso pmon. Revisar el alert log." ;;
        *) add_find 2 "BD $sid: no se pudo consultar${ora:+ ($ora)}. Ver mensajes en su seccion." ;;
      esac
    fi
    return
  fi

  hostn=$(dk "$sid" HOST)
  alert_scan "$sid"
  ver=$(dk "$sid" VERSION); role=$(dk "$sid" ROLE); omode=$(dk "$sid" OPEN_MODE); rac=$(dk "$sid" RAC)
  cpuc=$(dk "$sid" P:cpu_count); ncpus=$(dk "$sid" NUM_CPUS); [ -z "$cpuc" ] && cpuc=$NCPU
  # Standard Edition 2: cada BD usa como maximo 16 hilos de CPU a la vez (8 por instancia en RAC); el resto espera en 'resmgr:cpu quantum'
  local cpuraw=$cpuc se2cap=""
  case "$(dk "$sid" BANNER)" in
    *"Standard Edition"*) se2cap=16; [ "$rac" = YES ] && se2cap=8
                          [ "$cpuc" -gt "$se2cap" ] 2>/dev/null && cpuc=$se2cap ;;
  esac
  DKV["$sid|V:CPUC_RAW"]=$cpuraw; DKV["$sid|V:SE2CAP"]=$se2cap
  secs=$(dk "$sid" SECS); nsamp=$(dk "$sid" NSAMP); [ -z "$nsamp" ] && nsamp=1; [ "$nsamp" = 0 ] && nsamp=1

  # --- metricas de carga (delta exacto en la ventana)
  local aas dbcpu bgcpu logons execs hparse parses commits calls lio prio prmb pwio pwmb redo ratio sev_aas dbpct
  aas=$(lpr "$sid" "TM:DB time" 1000000); dbcpu=$(lpr "$sid" "TM:DB CPU" 1000000); bgcpu=$(lpr "$sid" "TM:background cpu time" 1000000)
  logons=$(lpr "$sid" "SS:logons cumulative"); execs=$(lpr "$sid" "SS:execute count"); hparse=$(lpr "$sid" "SS:parse count (hard)")
  parses=$(lpr "$sid" "SS:parse count (total)"); commits=$(lpr "$sid" "SS:user commits"); calls=$(lpr "$sid" "SS:user calls")
  lio=$(lpr "$sid" "SS:session logical reads"); prio=$(lpr "$sid" "SS:physical read total IO requests"); prmb=$(lpr "$sid" "SS:physical read total bytes" 1048576)
  pwio=$(lpr "$sid" "SS:physical write total IO requests"); pwmb=$(lpr "$sid" "SS:physical write total bytes" 1048576); redo=$(lpr "$sid" "SS:redo size" 1048576)
  ratio=$(div "$aas" "$cpuc" 2)
  sev_aas=$(sev_hi "$ratio" $AAS_WARN $AAS_CRIT)
  dbpct=$(awk -v a="$dbcpu" -v b="$bgcpu" -v n="$NCPU" 'BEGIN{printf "%.0f", (a+b)*100/n}')
  DKV["$sid|V:AAS"]=$aas; DKV["$sid|V:RATIO"]=$ratio; DKV["$sid|V:SEV_AAS"]=$sev_aas; DKV["$sid|V:DBCPU"]=$(awk -v a="$dbcpu" -v b="$bgcpu" 'BEGIN{printf "%.2f", a+b}')
  DKV["$sid|V:LOGONS"]=$logons; DKV["$sid|V:HPARSE"]=$hparse; DKV["$sid|V:EXECS"]=$execs; DKV["$sid|V:COMMITS"]=$commits; DKV["$sid|V:CPUC"]=$cpuc

  # --- agregacion del muestreo
  grep '^@@S|' "$dat" | cut -c5- > "$TMPD/smp_$sid"
  awk -F'|' -v H="$hostn" "$AWKLIB"'
   { tot++; cls[$8]++; ev[$7 "|" $8]++; o=norm($12); og[o "|" $9]++
     if ($6!="-") { s=$6; sq[s]++; if ($8=="CPU") sqc[s]++
       k=s SUBSEP $1 "," $2; if (!(k in seen)) { seen[k]=1; sqn[s]++ }
       k=s SUBSEP $7; se[k]++; if (se[k]>sqbe[s]) { sqbe[s]=se[k]; sqe[s]=$7 }
       k=s SUBSEP o;  so[k]++; if (so[k]>sqbo[s]) { sqbo[s]=so[k]; sqo[s]=o }
       k=s SUBSEP $5; su[k]++; if (su[k]>sqbu[s]) { sqbu[s]=su[k]; squ[s]=$5 } }
     ss=$1 "," $2; sn[ss]++; sp[ss]=$3; sus[ss]=$5; sorg[ss]=o; smod[ss]=$9; if ($8=="CPU") sc[ss]++
     k=ss SUBSEP $7; xe[k]++; if (xe[k]>sbe[ss]) { sbe[ss]=xe[k]; sev[ss]=$7 }
     k=ss SUBSEP $6; xq[k]++; if (xq[k]>sbq[ss]) { sbq[ss]=xq[k]; ssq[ss]=$6 }
     if ($16+0>slc[ss]) slc[ss]=$16+0
     if ($14!="") { b=$13 "|" $14; bl[b]++; k=b SUBSEP $7; be2[k]++; if (be2[k]>bbe[b]) { bbe[b]=be2[k]; bev[b]=$7 } } }
   END {
     printf "TOT|%d\n", tot
     for (k in cls) printf "CLS|%s|%d\n", k, cls[k]
     for (k in ev)  printf "EVT|%s|%d\n", k, ev[k]
     for (k in og)  printf "ORI|%s|%d\n", k, og[k]
     for (s in sq)  printf "SQL|%s|%d|%d|%s|%s|%s|%d\n", s, sq[s], sqn[s], sqe[s], sqo[s], squ[s], sqc[s]
     for (s in sn)  printf "SES|%s|%d|%s|%s|%s|%s|%s|%s|%d|%d\n", s, sn[s], sp[s], sus[s], sev[s], ssq[s], sorg[s], smod[s], sc[s], slc[s]
     for (b in bl)  printf "BLK|%s|%d|%s\n", b, bl[b], bev[b] }' "$TMPD/smp_$sid" > "$agg"
  local tot; tot=$(awk -F'|' '$1=="TOT"{print $2}' "$agg"); [ -z "$tot" ] && tot=0

  sev=$sev_aas
  local hdr
  hdr="BASE DE DATOS: $inst  ($(dk "$sid" DB_NAME), $ver, rol $role, $omode"
  [ "$rac" = YES ] && hdr="$hdr, RAC nodo $(dk "$sid" THREAD)"
  section "$hdr)" "$sev"

  # ======================= BD-1 CARGA =======================
  subsec "BD-1  CARGA DE LA BD durante la medicion ($(div "$secs" 1 1) s, $(dk "$sid" T_START) -> $(dk "$sid" T_END))"
  if [ "$cpuc" != "$cpuraw" ]; then
    printf '   %-34s %8s   vs %s CPUs utilizables (SE2; CPU_COUNT %s)  ->  %s por CPU  %s\n' "Sesiones activas promedio (AAS)" "$aas" "$cpuc" "$cpuraw" "$ratio" "$(sevtag "$sev_aas")"
  else
    printf '   %-34s %8s   vs CPU_COUNT %s  ->  %s por CPU  %s\n' "Sesiones activas promedio (AAS)" "$aas" "$cpuc" "$ratio" "$(sevtag "$sev_aas")"
  fi
  printf '   %-34s %8s CPUs  (sesiones %s + procesos internos %s) = %s%% del servidor\n' "CPU consumida por la BD" "$(awk -v a="$dbcpu" -v b="$bgcpu" 'BEGIN{printf "%.2f", a+b}')" "$dbcpu" "$bgcpu" "$dbpct"
  printf '   %-34s %8s /s  (procesos de sesion con < 60 s de vida en el SO: %s)\n' "Conexiones nuevas (logons)" "$logons" "${OS[YOUNG_FG]:-0}"
  printf '   %-34s %8s /s  |  parses %s/s, de ellos HARD parse %s/s\n' "Ejecuciones de SQL" "$(hnum "$execs")" "$(hnum "$parses")" "$hparse"
  printf '   %-34s %8s /s  |  llamadas de usuario %s/s\n' "Commits" "$(hnum "$commits")" "$(hnum "$calls")"
  printf '   %-34s %8s bloques/s\n' "Lecturas logicas (memoria)" "$(hnum "$lio")"
  printf '   %-34s %8s IOPS = %s MB/s\n' "Lecturas fisicas (disco)" "$(hnum "$prio")" "$prmb"
  printf '   %-34s %8s IOPS = %s MB/s   |  redo %s MB/s\n' "Escrituras fisicas (disco)" "$(hnum "$pwio")" "$pwmb" "$redo"
  local lr lfs lpw
  lr=$(evlat "$sid" "db file sequential read"); [ -z "$lr" ] && lr=$(evlat "$sid" "cell single block physical read")
  lfs=$(evlat "$sid" "log file sync"); lpw=$(evlat "$sid" "log file parallel write")
  DKV["$sid|V:LAT_READ"]=$lr; DKV["$sid|V:LAT_LFS"]=$lfs; DKV["$sid|V:LAT_LGWR"]=$lpw
  printf '   %-34s lectura 1 bloque %s ms | commit (log file sync) %s ms | escritura redo %s ms  %s\n' "Latencia de I/O vista por la BD" "${lr:--}" "${lfs:--}" "${lpw:--}" "$( [ -n "$lr" ] && sevtag "$(sev_hi "$lr" $AWAIT_WARN $AWAIT_CRIT)")"
  # lecturas "fisicas" de Oracle que en realidad sirve la cache de Linux (datafiles en filesystem sin direct I/O)
  if ! grep -q '^@@ASMDG|' "$dat" && fge "$prmb" 20 && fge "$prmb" "$(awk -v d="${OS[DISK_RMBS]:-0}" 'BEGIN{print d*2}')"; then
    local dcp; dcp=$(awk -v a="$prmb" -v d="${OS[DISK_RMBS]:-0}" 'BEGIN{ v=(a-d)*100/a; if (v<0) v=0; printf "%.0f", v }')
    DKV["$sid|V:DCACHE"]=$dcp
    wrapp "   ${cY}OJO: " "        " "la BD 'lee de disco' $prmb MB/s pero los discos del servidor solo entregan ${OS[DISK_RMBS]:-0} MB/s: ~$dcp% de esas lecturas las sirve la cache de Linux (memoria del SO), no el disco.${cN}"
    add_find 1 "BD $sid: ~$dcp% de las lecturas fisicas de Oracle ($prmb MB/s) las sirve la cache de Linux (disco real ${OS[DISK_RMBS]:-0} MB/s): doble cache. Si se activa direct I/O (filesystemio_options=SETALL) sin crecer la buffer cache ni corregir el SQL, esas lecturas irian al disco real."
  fi
  [ -n "$se2cap" ] && [ "$cpuc" != "$cpuraw" ] && wrapp "   ${cY}Standard Edition 2:${cN} " "      " "la licencia limita cada BD a $se2cap hilos de CPU usados a la vez (aunque el servidor tenga $cpuraw). Si mas sesiones quieren CPU, esperan en 'resmgr:cpu quantum'. La capacidad real de CPU de esta BD es $se2cap: el script mide la carga contra ese numero."
  [ -n "$ncpus" ] && [ "$ncpus" != "$cpuraw" ] && printf '   %sCPU_COUNT (%s) distinto de las CPUs del servidor (%s): instance caging / Resource Manager (%s).%s\n' "$cY" "$cpuraw" "$ncpus" "$(dk "$sid" P:resource_manager_plan)" "$cN"
  tip "AAS = cuantas sesiones, en promedio, trabajaban o esperaban AL MISMO TIEMPO. Es la carga de la BD." \
      "AAS por CPU: <0.7 holgado | 0.7-1 al limite | >1 hay cola (las sesiones esperan turno y todo se vuelve lento)." \
      "Logons/s alto = la aplicacion abre/cierra conexiones (cada una crea un proceso en Linux y gasta CPU)." \
      "Latencia vista por la BD = promedio real de sus esperas de I/O en la ventana (sirve tambien en Exadata/ASM, donde el SO no ve el disco)."

  # ======================= BD-2 EN QUE SE VA EL TIEMPO =======================
  subsec "BD-2  EN QUE SE VA EL TIEMPO  (pregunta 3; muestreo de V\$SESSION cada 1 s, $nsamp muestras)"
  if [ "$tot" -eq 0 ]; then
    echo "   No hubo sesiones activas no ociosas durante la medicion: la BD estaba tranquila."
    DKV["$sid|V:TOPCLS"]="-"
  else
    local spec mx samp_aas
    samp_aas=$(div "$tot" "$nsamp" 2)
    spec=$(grep '^CLS|' "$agg" | while IFS='|' read -r _ c n; do printf '%s:%s ' "$(cls_letter "$c")" "$(div "$n" "$nsamp" 3)"; done)
    spec=$(echo "$spec" | tr ' ' '\n' | awk -F: 'NF==2{a[$1]+=$2} END{split("C I X L G K S F O",o," "); for(i=1;i<=9;i++) if (o[i] in a) printf "%s:%s ", o[i], a[o[i]]}')
    mx=$(awk -v a="$samp_aas" -v c="$cpuc" 'BEGIN{m=(a>c)?a:c; printf "%.2f", m*1.1}')
    printf '   AHORA  AAS %-6s %s\n' "$samp_aas" "$(stackbar "$spec" "$cpuc" "$mx" 60)"
    printf '   %s(%s)%s\n\n' "$cC" "$LEGEND" "$cN"
    printf '   %-16s %7s %5s  %-20s  %s\n' "CLASE" "AAS" "%" "" "QUE SIGNIFICA"
    grep '^CLS|' "$agg" | sort -t'|' -k3,3nr | while IFS='|' read -r _ c n; do
      printf '   %-16s %7s %4s%%  %s  %s\n' "$c" "$(div "$n" "$nsamp" 2)" "$(pctof "$n" "$tot")" "$(bar "$(pctof "$n" "$tot")" 20)" "$(explain_class "$c")"
    done
    local c n
    for c in CPU "User I/O" Concurrency Application Cluster Commit Configuration Scheduler; do
      n=$(awk -F'|' -v c="$c" '$1=="CLS" && $2==c {print $3}' "$agg"); DKV["$sid|V:PCT_$c"]=$(pctof "${n:-0}" "$tot")
    done
    n=$(awk -F'|' '$1=="CLS" && $2=="System I/O" {print $3}' "$agg"); DKV["$sid|V:PCT_User I/O"]=$(awk -v a="${DKV[$sid|V:PCT_User I/O]}" -v b="$(pctof "${n:-0}" "$tot")" 'BEGIN{print a+b}')
    IFS='|' read -r _ c n < <(grep '^CLS|' "$agg" | sort -t'|' -k3,3nr | head -1)
    DKV["$sid|V:TOPCLS"]=$c; DKV["$sid|V:TOPCLS_PCT"]=$(pctof "$n" "$tot")
    DKV["$sid|V:CLS_TXT"]=$(grep '^CLS|' "$agg" | sort -t'|' -k3,3nr | head -3 | awk -F'|' -v t="$tot" '{printf "%s%s %.0f%%", (NR>1?" | ":""), $2, $3*100/t}')
    echo
    printf '   %-44s %-14s %7s %5s\n' "PRINCIPALES EVENTOS" "CLASE" "AAS" "%"
    grep '^EVT|' "$agg" | sort -t'|' -k4,4nr | head -8 > "$TMPD/evt_$sid"
    local ev cl ex i=0
    while IFS='|' read -r _ ev cl n; do
      i=$((i + 1))
      printf '   %-44.44s %-14.14s %7s %4s%%\n' "$ev" "$cl" "$(div "$n" "$nsamp" 2)" "$(pctof "$n" "$tot")"
      ex=$(explain_event "$ev"); [ -n "$ex" ] && [ "$QUIET" != 1 ] && printf '   %s   -> %s%s\n' "$cC" "$ex" "$cN"
      [ $i -le 3 ] && { DKV["$sid|V:EV$i"]=$ev; DKV["$sid|V:EV${i}_PCT"]=$(pctof "$n" "$tot"); }
    done < "$TMPD/evt_$sid"
    tip "Se excluyen esperas OCIOSAS (sesiones esperando trabajo). Ver al final de BD-6 cuantas habia." \
        "ON CPU incluye esperar en la cola de CPU del SO: si ON CPU supera el CPU_COUNT, el exceso es fila."
  fi

  # ======================= BD-3 SQL =======================
  subsec "BD-3  SQL QUE MAS CARGA GENERA  (pregunta 4)"
  if [ "$tot" -gt 0 ] && grep -q '^SQL|' "$agg"; then
    echo "   a) Por actividad (muestreo: % del tiempo que las sesiones pasaron en ese SQL)"
    printf '   %-2s %-14s %5s %6s %4s %-28s %-24s %s\n' "#" "SQL_ID" "%ACT" "AAS" "SES" "EVENTO PRINCIPAL" "ORIGEN (app)" "USUARIO"
    grep '^SQL|' "$agg" | sort -t'|' -k3,3nr | head -6 > "$TMPD/topsql_$sid"
    local id cnt nses tev ori usr cpun j=0 txt
    while IFS='|' read -r _ id cnt nses tev ori usr cpun; do
      j=$((j + 1))
      printf '   %-2s %-14s %4s%% %6s %4s %-28.28s %-24.24s %s\n' "$j" "$id" "$(pctof "$cnt" "$tot")" "$(div "$cnt" "$nsamp" 2)" "$nses" "$tev" "$ori" "$usr"
      txt=$(sqltxt "$sid" "$id"); [ -n "$txt" ] && printf '      %s%.100s%s\n' "$cC" "$txt" "$cN"
      if [ $j = 1 ]; then DKV["$sid|V:TOPSQL"]=$id; DKV["$sid|V:TOPSQL_PCT"]=$(pctof "$cnt" "$tot"); DKV["$sid|V:TOPSQL_EV"]=$tev; DKV["$sid|V:TOPSQL_ORI"]=$ori; DKV["$sid|V:TOPSQL_SES"]=$nses; DKV["$sid|V:TOPSQL_CPU"]=$(pctof "$cpun" "$cnt"); fi
    done < "$TMPD/topsql_$sid"
  else
    echo "   a) Sin SQL activos en el muestreo."
  fi
  # sesiones activas con SQL: cuanto llevan, lecturas en la ventana y avance (@@LONG)
  grep '^@@LONG|' "$dat" | cut -d'|' -f2- > "$TMPD/long_$sid"
  local bs; bs=$(dk "$sid" P:db_block_size); case "$bs" in ''|*[!0-9]*) bs=8192 ;; esac
  DKV["$sid|V:BS"]=$bs
  # sqld: 1 id|2 flag|3 CPUs|4 ejec/s|5 ms/ejec|6 gets/ejec|7 fis/ejec|8 filas/ejec|9 planes|10 AAS|11 fis/s|12 texto|13 en curso|14 ejec total|15 fis total|16 seg total
  grep '^@@SQLD|' "$dat" | cut -d'|' -f2- | awk -F'|' -v s="${secs:-1}" '
    { e=($5>0) ? $5 : 1; t=$10; gsub(/[ \t]+/," ",t); sub(/^ /,"",t)
      printf "%s|%s|%.3f|%.2f|%.1f|%.0f|%.1f|%.1f|%s|%.3f|%.2f|%s|%s|%.0f|%.0f|%.1f\n", $1, $2, $3/s, $5/s, $4*1000/e, $6/e, $7/e, $8/e, $9, $4/s, $7/s, t, ($5>0 ? "" : "en curso"), $11, $12, $13 }' > "$TMPD/sqld_$sid"
  if [ -s "$TMPD/sqld_$sid" ]; then
    echo
    echo "   b) Medido en V\$SQLSTATS (consumo EXACTO durante la ventana, ordenado por CPU)"
    printf '   %-14s %6s %7s %10s %9s %10s %10s %8s %6s  %s\n' "SQL_ID" "CPUs" "EJEC/s" "VECES EJEC" "TIEMPO/EJ" "GETS/EJEC" "FIS/EJEC" "FILAS/EJ" "PLANES" "SQL"
    sort -t'|' -k3,3nr "$TMPD/sqld_$sid" | head -8 | awk -F'|' -v H="$hostn" "$AWKLIB"'
      { pl=($12 ~ /^ *(BEGIN|DECLARE|begin|declare|CALL|call)/) ? "[PL/SQL] " : ""
        if ($13=="en curso") ms="en curso"; else if ($5>=1000) ms=sprintf("%.1f s",$5/1000); else ms=sprintf("%.1f ms",$5)
        printf "   %-14s %6.2f %7s %10s %9s %10s %10s %8s %6s  %s\n", $1, $3, hn($4), hc($14), ms, hn($6), hn($7), hn($8), $9, cut(pl $12,40) }'
    IFS='|' read -r id _ cpun execs _ gets fis _ _ _ _ txt _ < <(sort -t'|' -k3,3nr "$TMPD/sqld_$sid" | head -1)
    DKV["$sid|V:CPUSQL"]=$id; DKV["$sid|V:CPUSQL_CPUS"]=$cpun; DKV["$sid|V:CPUSQL_EXS"]=$execs; DKV["$sid|V:CPUSQL_GETS"]=$gets; DKV["$sid|V:CPUSQL_FIS"]=$fis
    # pistas sobre el SQL que mas CPU consume (patrones frecuentes)
    if printf '%s' "$txt" | tr '[:lower:]' '[:upper:]' | grep -qE 'COUNT *\([^)]*\) *OVER *\('; then
      DKV["$sid|V:CPUSQL_HINT"]="usa COUNT(...) OVER(): en cada consulta (cada pagina de una pantalla) calcula el TOTAL de filas, asi que recorre todo el resultado aunque muestre pocas. Patron de paginacion: contar aparte o indice que cubra el filtro."
    elif fge "$gets" 100000; then
      DKV["$sid|V:CPUSQL_HINT"]="lee $(hnum "$gets") bloques de memoria en CADA ejecucion. Un acceso por indice selectivo lee decenas o cientos: revisar plan (full scan, join sin indice, estadisticas)."
    fi
    [ "$QUIET" != 1 ] && [ -n "$(dk "$sid" V:CPUSQL_HINT)" ] && wrapp "   ${cY}PISTA $id: " "      " "$(dk "$sid" V:CPUSQL_HINT)${cN}"
    if awk -F'|' '$11>=50{f=1} END{exit !f}' "$TMPD/sqld_$sid"; then
      echo
      printf '   c) Los que mas leen de DISCO  (FIS = bloques leidos de disco; 1 bloque = %s KB)\n' "$((bs / 1024))"
      printf '   %-14s %7s %8s %7s %7s %9s %10s %4s %8s  %s\n' "SQL_ID" "FIS/s" "FIS/MIN" "GB/MIN" "EJEC/s" "FIS/EJEC" "VECES EJEC" "SES" "LLEVA" "SQL"
      sort -t'|' -k11,11nr "$TMPD/sqld_$sid" | head -5 > "$TMPD/iosql_$sid"
      awk -F'|' -v bs="$bs" -v H="$hostn" "$AWKLIB"'
        FILENAME==ARGV[1] { n[$8]++; if ($9+0>ag[$8]) ag[$8]=$9+0; next }
        { ses=($1 in n) ? n[$1] : 0; ll=($1 in n) ? hdur(ag[$1]) : "-"
          printf "   %-14s %7s %8s %7.1f %7s %9s %10s %4s %8s  %s\n", $1, hn($11), hn($11*60), $11*60*bs/1073741824, hn($4), hn($7), hc($14), ses, ll, cut($12,36) }' "$TMPD/long_$sid" "$TMPD/iosql_$sid"
      local fpm gbm ext fpe
      IFS='|' read -r id _ _ execs _ _ fpe _ _ _ fis txt _ ext _ < <(head -1 "$TMPD/iosql_$sid")
      fpm=$(awk -v f="$fis" 'BEGIN{printf "%.0f", f*60}'); gbm=$(awk -v f="$fis" -v b="$bs" 'BEGIN{printf "%.1f", f*60*b/1073741824}')
      ori=$(sql_origin "$sid" "$id")
      DKV["$sid|V:IOSQL"]=$id; DKV["$sid|V:IOSQL_FIS"]=$fis; DKV["$sid|V:IOSQL_MIN"]=$fpm; DKV["$sid|V:IOSQL_GBMIN"]=$gbm
      DKV["$sid|V:IOSQL_FPE"]=$fpe; DKV["$sid|V:IOSQL_EXT"]=$ext; DKV["$sid|V:IOSQL_EXS"]=$execs
      wrapp "   ${cB}=> " "      " "SQL $id lee $(hnum "$fis") bloques/s de disco x 60 s = $(hnum2 "$fpm") bloques POR MINUTO ($gbm GB/min). Cada ejecucion lee $(hnum "$fpe") bloques y lleva $(hcnt "$ext") ejecuciones desde que esta en memoria${ori:+ (origen $ori)}.${cN}"
      if fge "$fpe" 10000 && fge "$ext" 100; then
        DKV["$sid|V:IOSQL_HINT"]="consulta REPETITIVA ($(hcnt "$ext") ejecuciones) que en cada una lee $(hnum "$fpe") bloques de disco: patron de 'polling' o validacion que recorre la tabla completa. Un indice selectivo sobre el filtro del WHERE (estado/fecha) normalmente la baja a decenas de bloques."
        [ "$QUIET" != 1 ] && wrapp "   ${cY}PISTA $id: " "      " "$(dk "$sid" V:IOSQL_HINT)${cN}"
      fi
      # sesiones que llevan mas de LONG_MIN con la misma query y leen mucho
      echo
      printf '   c2) Sesiones con la MISMA query hace mas de %s min y lecturas elevadas (>= %s bloques/s)\n' "$LONG_MIN" "$(hnum "$READS_HI")"
      awk -F'|' -v s="${secs:-1}" -v lm="$((LONG_MIN * 60))" -v rh="$READS_HI" -v bs="$bs" -v H="$hostn" "$AWKLIB"'
        { r=$12/s; if ($9+0 < lm || r < rh) next; est=r*$9
          printf "%s|%s|%s|%s|%d|%.0f|%.0f|%.1f|%s\n", $1 "," $2, $4, norm($5), $8, $9, r, est, est*bs/1073741824, $14 }' "$TMPD/long_$sid" | sort -t'|' -k7,7nr | head -8 > "$TMPD/heavy_$sid"
      if [ -s "$TMPD/heavy_$sid" ]; then
        local a b c d e f g h
        printf '   %-12s %-14s %-24s %-14s %8s %7s %8s %22s %10s\n' "SID,SERIAL" "USUARIO" "ORIGEN" "SQL_ID" "LLEVA" "FIS/s" "FIS/MIN" "~LEIDO EN LO QUE LLEVA" "DESDE LOGON"
        awk -F'|' "$AWKLIB"'{ printf "   %-12s %-14.14s %-24.24s %-14s %8s %7s %8s %22s %10s\n", $1, $2, $3, $4, hdur($5), hn($6), hn($6*60), hn($7) " (" $8 " GB)", hn($9) }' "$TMPD/heavy_$sid"
        DKV["$sid|V:HEAVY_N"]=$(wc -l < "$TMPD/heavy_$sid" | tr -d ' ')
        IFS='|' read -r a b c d e f g h _ < <(head -1 "$TMPD/heavy_$sid")
        DKV["$sid|V:HEAVY1"]="SID $a ($b, $c) con SQL $d lleva $(hdur "$e") leyendo $(hnum "$f") bloques/s (~$(hnum "$g") bloques, $h GB en lo que lleva)"
        add_find 2 "BD $sid: $(dk "$sid" V:HEAVY_N) sesion(es) con la misma query hace mas de $LONG_MIN min y lecturas elevadas. La principal: ${DKV[$sid|V:HEAVY1]}."
      else
        echo "   Ninguna: las lecturas vienen de ejecuciones cortas y repetidas (ver VECES EJEC), no de una query larga."
      fi
    fi
  fi
  tip "CPUs = cuantas CPUs completas consumio ese SQL. GETS/EJEC = bloques leidos de MEMORIA por ejecucion (>10K en OLTP = demasiado: plan/indice)." \
      "VECES EJEC = ejecuciones desde que el SQL entro a la memoria (shared pool). Muchas veces x muchos bloques por vez = la carga se multiplica." \
      "EJEC/s muy alto con TIEMPO/EJ bajo = SQL rapido pero ejecutado en exceso (logica de la aplicacion, cache, N+1)." \
      "FIS/MIN = FIS/s x 60 (lo que saca del disco en 1 minuto). LLEVA = cuanto lleva la ejecucion mas antigua en curso." \
      "~LEIDO = FIS/s medido x tiempo que lleva (estimado). DESDE LOGON = lecturas exactas de la sesion desde que se conecto." \
      "PLANES >1 = el SQL cambio de plan: causa clasica de 'ayer andaba bien'. [PL/SQL] incluye el SQL que llama por dentro."

  # ======================= BD-4 ORIGEN =======================
  if [ "$tot" -gt 0 ]; then
    local o m n
    subsec "BD-4  DE DONDE VIENE LA CARGA  (aplicacion = MACHINE; pods de Kubernetes agrupados por deployment)"
    printf '   %-34s %-30s %7s %5s\n' "ORIGEN" "MODULO" "AAS" "%"
    grep '^ORI|' "$agg" | sort -t'|' -k4,4nr | head -8 | while IFS='|' read -r _ o m n; do
      printf '   %-34.34s %-30.30s %7s %4s%%\n' "$o" "$m" "$(div "$n" "$nsamp" 2)" "$(pctof "$n" "$tot")"
    done
    # ranking por aplicacion (origen) con su modulo principal: origen|muestras|%|modulo
    grep '^ORI|' "$agg" | awk -F'|' -v t="$tot" '{ a[$2]+=$4; if ($4>bm[$2]) { bm[$2]=$4; md[$2]=$3 } }
      END { for (k in a) printf "%s|%d|%.0f|%s\n", k, a[k], a[k]*100/t, md[k] }' | sort -t'|' -k2,2nr > "$TMPD/orirank_$sid"
    IFS='|' read -r o n _ < <(head -1 "$TMPD/orirank_$sid")
    DKV["$sid|V:TOPORI"]=$o; DKV["$sid|V:TOPORI_PCT"]=$(pctof "$n" "$tot")
    DKV["$sid|V:ORI_TXT"]=$(head -3 "$TMPD/orirank_$sid" | awk -F'|' '{ m=$4; l=$1; if (m ~ /SQL\*Plus|sqlplus/) l=l " (SQL*Plus)"; printf "%s%s %s%%", (NR>1 ? " | " : ""), l, $3 }')
    tip "Sirve para llamar al equipo correcto: el origen dice que aplicacion/microservicio genera la carga."
  fi

  # ======================= BD-5 CRUCE =======================
  subsec "BD-5  CRUCE PROCESO DEL SO <-> SESION DE LA BD  (que hizo cada PID DURANTE la medicion)"
  grep '^@@XR|' "$dat" | cut -d'|' -f2- > "$TMPD/xr_$sid"
  # actividad de cada SPID en el muestreo (misma ventana que el CPU medido en Linux)
  awk -F'|' '{ p=$3; n[p]++; if ($8=="CPU") c[p]++
               k=p SUBSEP $6; q[k]++; if (q[k]>bq[p]) { bq[p]=q[k]; sq[p]=$6 }
               k=p SUBSEP $7; e[k]++; if (e[k]>be[p]) { be[p]=e[k]; ev[p]=$7 } }
       END { for (p in n) printf "%s|%d|%d|%s|%s\n", p, n[p], c[p], sq[p], ev[p] }' "$TMPD/smp_$sid" > "$TMPD/spid_$sid"
  local sl; sl=$(echo "$sid" | tr '[:upper:]' '[:lower:]')
  awk -F'|' -v s="$sl" -v ns="$nsamp" -v H="$hostn" "$AWKLIB"'
    FILENAME==ARGV[1] { if (tolower($4)==s && $3=="DBFG" && $6>=1) { cpu[$1]=$6; age[$1]=$9; ord[++n]=$1 } next }
    FILENAME==ARGV[2] { act[$1]=$2; acpu[$1]=$3; asq[$1]=$4; aev[$1]=$5; next }
    { if (!($1 in id)) { id[$1]=$2; usr[$1]=$4; ori[$1]=norm($9); now[$1]=$6; st[$1]=$5; last[$1]=($7!="-") ? $7 : $12 } }
    END {
      for (i=1; i<=n; i++) { p=ord[i]; if (!(p in id)) continue
        a=act[p]+0
        if (a>0) { sqv=asq[p]; evv=aev[p]; if (sqv=="-" || sqv=="") sqv="(sin SQL_ID)" }
        else     { sqv=(last[p]!="" && last[p]!="-") ? last[p] "*" : "-"; evv="llamadas cortas" }
        if (st[p]=="INACTIVE" || now[p] ~ /^SQL\*Net message from client/) ahora="esperando a la app"
        else if (now[p]=="-") ahora="sin sesion"; else ahora=now[p]
        printf "%s|%.1f|%s|%s|%s|%s|%d/%d|%s|%s|%s\n", p, cpu[p], hdur(age[p]), id[p], usr[p], ori[p], a, ns, sqv, evv, ahora } }
  ' "$TMPD/procs" "$TMPD/spid_$sid" "$TMPD/xr_$sid" | sort -t'|' -k2,2nr | head -12 > "$TMPD/xrj_$sid"
  if [ -s "$TMPD/xrj_$sid" ]; then
    local a b c d e f g
    printf '   %-8s %5s %7s %-6s %-16s %-22s %-7s %-14s %-24s %s\n' "PID" "%CPU" "EDAD" "SID" "USUARIO" "ORIGEN" "ACTIVA" "SQL_ID" "QUE HACIA (ventana)" "AHORA"
    awk -F'|' '{ printf "   %-8s %5.1f %7s %-6s %-16.16s %-22.22s %-7s %-14s %-24.24s %.26s\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, $10 }' "$TMPD/xrj_$sid"
    DKV["$sid|V:SPIN"]=$(awk -F'|' '$2>=40 && $9 ~ /^(cursor:|library cache|latch|row cache)/ {n++} END{print n+0}' "$TMPD/xrj_$sid")
    DKV["$sid|V:SPIN_EV"]=$(awk -F'|' '$2>=40 && $9 ~ /^(cursor:|library cache|latch|row cache)/ {print $9; exit}' "$TMPD/xrj_$sid")
    IFS='|' read -r a b _ c d _ e f g _ < <(head -1 "$TMPD/xrj_$sid")
    DKV["$sid|V:XR1"]="PID $a ($b% CPU) = SID $c ($d), activa $e muestras, SQL $f ($g)"
    tip "ACTIVA = en cuantas de las $nsamp muestras la sesion estaba trabajando. SQL_ID y QUE HACIA son de esa misma ventana." \
        "'llamadas cortas' = consume CPU con llamadas tan rapidas que no coinciden con las muestras (OLTP); SQL_ID* = ultimo SQL que ejecuto." \
        "Si un PID con mucho CPU figura 'esperando' cursor:/latch/library cache, esta girando (spin) en CPU por concurrencia."
  else
    echo "   Sin sesiones de esta BD con consumo de CPU medible en la ventana."
  fi
  # procesos internos con CPU, explicados
  local bgl
  bgl=$(awk -F'|' -v s="$sl" '$3=="DBBG" && tolower($4)==s && $6>=2 { b=$15; sub(/^ora_/,"",b); sub(/_.*$/,"",b); printf "%s|%.1f\n", b, $6 }' "$TMPD/procs" | sort -t'|' -k2,2nr | head -5 | awk -F'|' '
    function d(b) { if (b ~ /^lms/) return "RAC: envia bloques al otro nodo"; if (b ~ /^(lmd|lmon|lck|lmhb)/) return "RAC: coordinacion global"
      if (b ~ /^(lgwr|lg[0-9])/) return "escribe redo"; if (b ~ /^(dbw|bw)/) return "escribe datos a disco"; if (b ~ /^arc/) return "archiva redo"
      if (b ~ /^j[0-9]/) return "job programado"; if (b ~ /^p[0-9]/) return "consulta en paralelo"; if (b ~ /^(m[0-9]|mmon|mmnl)/) return "AWR/mantenimiento"
      if (b ~ /^cjq/) return "coordinador de jobs"; if (b ~ /^q[0-9m]/) return "colas AQ"; if (b ~ /^w[0-9]/) return "mantenimiento de espacio"
      if (b ~ /^scmn/) return "proceso multihilo"; if (b ~ /^rvwr/) return "escribe flashback logs"; if (b ~ /^(tt|nss|lns|rfs)/) return "Data Guard: transporte de redo"
      if (b ~ /^(ckpt)/) return "checkpoint"; if (b ~ /^(smon|pmon|clmn)/) return "limpieza/recuperacion"; if (b ~ /^asmb/) return "conexion con ASM"; return "proceso interno" }
    { printf "%s%s %s%% (%s)", (NR>1 ? " | " : ""), $1, $2, d($1) }')
  [ -n "$bgl" ] && printf '\n   Procesos internos con CPU: %s\n' "$bgl"

  # ======================= BD-6 SESIONES Y BLOQUEOS =======================
  subsec "BD-6  SESIONES ACTIVAS AHORA (sin esperas ociosas) Y BLOQUEOS"
  if grep -q '^@@ACT|' "$dat"; then
    printf '   %-12s %-8s %-16s %-14s %-30s %8s %8s %-9s %s\n' "SID,SERIAL" "SPID" "USUARIO" "SQL_ID" "ESTADO / EVENTO" "LLAMADA" "EN EST." "BLOQ.POR" "ORIGEN"
    grep '^@@ACT|' "$dat" | cut -d'|' -f2- | head -15 | awk -F'|' -v H="$hostn" "$AWKLIB"'
      { b=($13!="") ? $12 ":" $13 : "-"
        printf "   %-12.12s %-8s %-16.16s %-14s %-30.30s %8s %8s %-9s %s\n", $1 "," $2, $3, $4, $5, $6, hdur($8), hdur($9), b, cut(norm($10),26) }'
  else
    echo "   No hay sesiones de usuario activas trabajando en este instante."
  fi
  if grep -q '^@@IDLE|' "$dat"; then
    printf '   %sSe omitieron %s sesiones ACTIVE en espera OCIOSA (no consumen): %s%s\n' "$cC" \
      "$(grep '^@@IDLE|' "$dat" | awk -F'|' '{s+=$3} END{print s}')" \
      "$(grep '^@@IDLE|' "$dat" | head -3 | awk -F'|' '{printf "%s%s (%s)", (NR>1?"; ":""), $2, $3}')" "$cN"
  fi
  printf '   Sesiones de usuario: %s conectadas, %s ACTIVE\n' "$(dk "$sid" SES_USER)" "$(dk "$sid" SES_ACTIVE)"
  local nb=0 fbi fbs nw mxw evb bu bst bsql bprev blce bev bmach bmod bser
  if grep -q '^@@BLK|' "$dat"; then
    echo
    printf '   %sBLOQUEOS EN CURSO%s (sesion que bloquea -> cuantas espera)\n' "$cR" "$cN"
    while IFS='|' read -r _ fbi fbs nw mxw evb bu bst bsql bprev blce bev bmach bmod bser; do
      nb=$((nb + 1))
      printf '   Bloqueador inst %s SID %s,%s  usuario %s  estado %s  ultima llamada hace %s  origen %s (%s)\n' "$fbi" "$fbs" "$bser" "$bu" "$bst" "$(hdur "$blce")" "$bmach" "$bmod"
      printf '      -> bloquea a %s sesion(es) de esta instancia, espera maxima %s, evento: %s\n' "$nw" "$(hdur "$mxw")" "$evb"
      printf '      -> SQL actual del bloqueador: %s | SQL anterior: %s | ahora esta: %s\n' "$bsql" "$bprev" "$bev"
      if [ $nb = 1 ]; then
        DKV["$sid|V:BLK"]="inst $fbi SID $fbs,$bser ($bu, $bst hace $(hdur "$blce"), origen $(echo "$bmach" | awk -v H="$hostn" "$AWKLIB"'{print norm($0)}')) bloquea a $nw sesiones (espera max $(hdur "$mxw"), $evb)"
        DKV["$sid|V:BLK_N"]=$nw; DKV["$sid|V:BLK_MX"]=$mxw; DKV["$sid|V:BLK_ST"]=$bst; DKV["$sid|V:BLK_SID"]="$fbi:$fbs"
      fi
    done < <(grep '^@@BLK|' "$dat" | head -5)
    tip "Bloqueador INACTIVE con 'ultima llamada' alta = la aplicacion hizo UPDATE/DELETE y no hizo COMMIT ni ROLLBACK." \
        "La decision de terminar una sesion es del negocio/DBA responsable: este script solo la identifica."
  else
    echo "   Bloqueos: ninguno en este instante."
  fi
  if grep -q '^BLK|' "$agg"; then
    printf '   Durante la medicion hubo esperas por bloqueo: %s\n' "$(grep '^BLK|' "$agg" | sort -t'|' -k4,4nr | head -3 | awk -F'|' -v n="$nsamp" '{printf "%sinst %s SID %s (%.1f AAS, %s)", (NR>1?"; ":""), $2, $3, $4/n, $5}')"
  fi
  DKV["$sid|V:NBLK"]=$nb

  # ======================= BD-6b CONEXIONES Y PROCESOS =======================
  render_conn "$sid"

  # ======================= BD-7 HISTORIA ASH =======================
  subsec "BD-7  DESDE CUANDO  (pregunta 5; historia ASH de los ultimos $ASH_MIN min)"
  if [ "$(dk "$sid" ASH_USED)" = 1 ] && grep -q '^@@ASHTL|' "$dat"; then
    printf '   %-6s %6s  %s\n' "HORA" "AAS" "CARGA POR MINUTO (cada letra = una fraccion de sesion activa)"
    grep '^@@ASHTL|' "$dat" | cut -d'|' -f2- | awk -F'|' -v c="$cpuc" -v w=60 '
      { s=$2+0; if (s<=0) s=60; n++; t[n]=$1
        a[n]=$3/s; cp[n]=$4/s; io[n]=$5/s; cn[n]=$6/s; ap[n]=$7/s; cl[n]=$8/s; cm[n]=$9/s; sc[n]=$10/s; cf[n]=$11/s
        ot[n]=a[n]-cp[n]-io[n]-cn[n]-ap[n]-cl[n]-cm[n]-sc[n]-cf[n]; if (ot[n]<0) ot[n]=0; if (a[n]>mx) mx=a[n] }
      function rep(ch,v,  k,s,i) { k=int(v*w/sc_+0.5); s=""; for (i=0;i<k;i++) s=s ch; return s }
      END { sc_=((mx>c) ? mx : c)*1.1; if (sc_<=0) sc_=1; pos=int(c*w/sc_+0.5); if (pos<1) pos=1
            for (i=1;i<=n;i++) { b=rep("C",cp[i]) rep("I",io[i]) rep("X",cn[i]) rep("L",ap[i]) rep("G",cl[i]) rep("K",cm[i]) rep("S",sc[i]) rep("F",cf[i]) rep("O",ot[i])
              if (length(b)<pos) { while (length(b)<pos-1) b=b " "; b=b "|" } else b=substr(b,1,pos-1) "|" substr(b,pos)
              printf "   %-6s %6.1f  %s\n", t[i], a[i], b }
            th=c*0.7; last=n; if (n>1 && a[n] < a[n-1]*0.5) last=n-1
            if (n==0) print "SINCE|SIN|0" > "/dev/stderr"
            else if (a[last]>=th) { k=last; while (k>1 && a[k-1]>=th) k--; printf "SINCE|DESDE|%s|%d|%.1f\n", t[k], last-k+1, a[last] > "/dev/stderr" }
            else { pk=0; for (i=1;i<=n;i++) if (a[i]>pk) { pk=a[i]; pt=t[i] }
                   if (pk>=th) printf "SINCE|PICO|%s|%.1f|%.1f\n", pt, pk, a[last] > "/dev/stderr"
                   else { for (i=1;i<=n;i++) s2+=a[i]; printf "SINCE|ESTABLE|%.1f|%.1f\n", s2/n, pk > "/dev/stderr" } } }
    ' 2> "$TMPD/since_$sid"
    printf '   %s(%s)%s\n' "$cC" "$LEGEND" "$cN"
    DKV["$sid|V:SINCE"]=$(cat "$TMPD/since_$sid" 2>/dev/null)
    local an; an=$(dk "$sid" ASH_N); local as; as=$(dk "$sid" ASH_SECS); [ -z "$as" ] && as=1
    echo
    printf '   %-2s %-14s %5s %6s %4s %-7s %-28s %-24s\n' "#" "SQL_ID" "%ACT" "AAS" "SES" "PLANES" "EVENTO PRINCIPAL" "ORIGEN"
    grep '^@@ASHSQL|' "$dat" | cut -d'|' -f2- | head -6 | awk -F'|' -v t="${an:-1}" -v s="$as" -v H="$hostn" "$AWKLIB"'
      { pl=($3>1) ? $3 " <--" : $3
        printf "   %-2d %-14s %4.0f%% %6.2f %4s %-7s %-28.28s %-24.24s\n", NR, $1, $2*100/(t>0?t:1), $2/s, $4, pl, $5, norm($7)
        tx=$9; gsub(/[ \t]+/," ",tx); sub(/^ /,"",tx); if (tx!="") printf "      %.100s\n", tx }'
    echo
    printf '   %-44s %-14s %5s\n' "EVENTOS EN LA VENTANA" "CLASE" "%"
    grep '^@@ASHEVT|' "$dat" | cut -d'|' -f2- | head -6 | awk -F'|' -v t="${an:-1}" '{ printf "   %-44.44s %-14.14s %4.0f%%\n", $1, $2, $3*100/(t>0?t:1) }'
    echo
    printf '   %-40s %7s\n' "ORIGEN EN LA VENTANA" "%"
    grep '^@@ASHORI|' "$dat" | cut -d'|' -f2- | awk -F'|' -v t="${an:-1}" -v H="$hostn" "$AWKLIB"'{ a[norm($1)]+=$3 } END { for (k in a) printf "%s|%d\n", k, a[k] }' | sort -t'|' -k2,2nr | head -5 | awk -F'|' -v t="${an:-1}" '{ printf "   %-40.40s %6.0f%%\n", $1, $2*100/(t>0?t:1) }'
    if grep -q '^@@ASHBLK|' "$dat"; then
      printf '   Bloqueadores (candados) en la ventana: %s\n' "$(grep '^@@ASHBLK|' "$dat" | head -3 | awk -F'|' -v s="$as" '{printf "%sinst %s SID %s,%s (%.1f AAS, %s)", (NR>1?"; ":""), $2, $3, $4, $5/s, $6}')"
    fi
    DKV["$sid|V:ASH_PHV"]=$(grep '^@@ASHSQL|' "$dat" | head -5 | awk -F'|' '$4>1 {printf "%s%s (%s planes)", (n++?", ":""), $2, $4}')
    tip "La linea | marca el CPU_COUNT: cuando la barra la cruza, la BD pidio mas CPU de la que tiene." \
        "PLANES >1 en la ventana = el SQL ejecuto con planes distintos (posible cambio de plan)."
  elif [ "$NO_ASH" = 1 ]; then
    echo "   No consultado (-n). Sin historia: solo se analizo la ventana de medicion."
  else
    echo "   No disponible: CONTROL_MANAGEMENT_PACK_ACCESS='$(dk "$sid" P:control_management_pack_access)' (sin Diagnostics Pack)."
    echo "   El script NO consulta ASH/AWR sin licencia. Para historia use OSWatcher o Statspack si existe."
  fi

  # ======================= BD-8 MEMORIA =======================
  subsec "BD-8  MEMORIA DE LA BD"
  local sga pga pgau pgaf pgat pgal mt ulp sgag hpok
  sga=$(dk "$sid" SGA_BYTES); pga=$(dk "$sid" "PGA:total PGA allocated"); pgau=$(dk "$sid" "PGA:total PGA inuse"); pgaf=$(dk "$sid" "PGA:total freeable PGA memory")
  pgat=$(dk "$sid" P:pga_aggregate_target); pgal=$(dk "$sid" P:pga_aggregate_limit); mt=$(dk "$sid" P:memory_target); ulp=$(dk "$sid" P:use_large_pages)
  sgag=$(div "$sga" 1073741824 1)
  DKV["$sid|V:SGA_GB"]=$sgag; DKV["$sid|V:PGA_GB"]=$(div "$pga" 1073741824 1)
  DKV["$sid|V:PGA_PT"]=$(pctof "$pga" "$pgat"); DKV["$sid|V:PGA_PL"]=$(pctof "$pga" "$pgal")
  DKV["$sid|V:SEV_PGA"]=$(maxsev "$(sev_hi "${DKV[$sid|V:PGA_PL]}" 75 85)" "$(sev_hi "${DKV[$sid|V:PGA_PT]}" 120 1000000)")
  [ -z "$pgat" ] || [ "$pgat" = 0 ] && DKV["$sid|V:PGA_PT"]=""
  printf '   %-24s %s GB   (use_large_pages=%s, filesystemio_options=%s)\n' "SGA" "$sgag" "${ulp:-?}" "$(dk "$sid" P:filesystemio_options)"
  if ! grep -q '^@@ASMDG|' "$dat"; then
    case "$(dk "$sid" P:filesystemio_options | tr '[:lower:]' '[:upper:]')" in
      SETALL|DIRECTIO) ;;
      *) printf '   %sDatafiles en filesystem con filesystemio_options=%s: cada bloque queda en la SGA Y en la cache de Linux (doble cache).%s\n' "$cY" "$(dk "$sid" P:filesystemio_options)" "$cN"
         add_find "$( [ "${OS[PAGING]}" = 1 ] && echo 2 || echo 1)" "BD $sid: datafiles en filesystem sin direct I/O (filesystemio_options=$(dk "$sid" P:filesystemio_options)): la cache de Linux ($(div "${OS[MEM_CACHED_MB]}" 1024 0) GB) duplica bloques de la SGA y compite por la RAM." ;;
    esac
  fi
  printf '   %-24s %s GB  (en uso %s GB, liberable %s GB)\n' "PGA asignada" "$(div "$pga" 1073741824 1)" "$(div "$pgau" 1073741824 1)" "$(div "$pgaf" 1073741824 1)"
  printf '   %-24s objetivo %s GB | limite %s GB | maximo historico %s GB\n' "PGA parametros" "$(div "$pgat" 1073741824 1)" "$(div "$pgal" 1073741824 1)" "$(div "$(dk "$sid" "PGA:maximum PGA allocated")" 1073741824 1)"
  if [ -n "$mt" ] && [ "$mt" != 0 ]; then
    printf '   %sMEMORY_TARGET=%s (AMM): la SGA vive en /dev/shm y NO puede usar HugePages.%s\n' "$cY" "$(div "$mt" 1073741824 1)G" "$cN"
    add_find 2 "BD $sid usa AMM (memory_target): incompatible con HugePages; con SGA grande aumenta PageTables y CPU de kernel."
  fi
  if fge "$sgag" 4; then
    hpok=$(awk -v h="${OS[HP_TOTAL_MB]:-0}" -v s="$sga" 'BEGIN{ if (h*1048576 >= s*0.98) print 1; else print 0 }')
    if [ "$hpok" = 1 ]; then
      printf '   HugePages del servidor (%s GB) alcanzan para esta SGA %s\n' "$(div "${OS[HP_TOTAL_MB]}" 1024 1)" "$(sevtag 0)"
    else
      if [ "${OS[HP_TOTAL]:-0}" = 0 ]; then
        printf '   %sSGA de %s GB SIN HugePages en el servidor.%s\n' "$cY" "$sgag" "$cN"
      else
        printf '   %sHugePages (%s GB) no alcanzan para la SGA (%s GB): parte queda en paginas normales.%s\n' "$cY" "$(div "${OS[HP_TOTAL_MB]}" 1024 1)" "$sgag" "$cN"
      fi
      hp_eval "$sid"
      add_find 2 "BD $sid: SGA de $sgag GB sin HugePages (PageTables $(div "${OS[PAGETABLES_MB]}" 1024 1) GB). HugePages: $(dk "$sid" V:HP_VERDICT); liberaria hasta ~$(dk "$sid" V:HP_FREEG) GB (ver BD-8)."
    fi
  fi
  if [ -n "$pgal" ] && [ "$pgal" != 0 ] && fge "$(pctof "$pga" "$pgal")" 85; then
    add_find 3 "BD $sid: PGA asignada ($(div "$pga" 1073741824 1) GB) al $(pctof "$pga" "$pgal")% del PGA_AGGREGATE_LIMIT: riesgo de ORA-04036 (sesiones terminadas)."
  elif [ -n "$pgat" ] && [ "$pgat" != 0 ] && fge "$(pctof "$pga" "$pgat")" 120; then
    add_find 2 "BD $sid: PGA asignada ($(div "$pga" 1073741824 1) GB) supera en $(($(pctof "$pga" "$pgat") - 100))% el PGA_AGGREGATE_TARGET."
  fi
  if grep -q '^@@PGAG|' "$dat"; then
    printf '   %-24s %s\n' "PGA por estado" "$(grep '^@@PGAG|' "$dat" | sort -t'|' -k4,4nr | awk -F'|' '{printf "%s%s %.1f GB (%s procesos)", (NR>1?" | ":""), $2, $4/1024, $3}')"
    local ina; ina=$(grep '^@@PGAG|INACTIVE|' "$dat" | cut -d'|' -f4)
    if [ -n "$ina" ] && fge "$ina" 2048 && fge "$(pctof "$((ina * 1048576))" "$pga")" 40; then
      DKV["$sid|V:PGA_INACT"]="$(div "$ina" 1024 1) GB de PGA retenida por sesiones INACTIVE ($(pctof "$((ina * 1048576))" "$pga")% del total)"
      add_find 1 "BD $sid: ${DKV[$sid|V:PGA_INACT]}. Memoria ocupada por pools de conexion ociosos, no consumo activo."
    fi
  fi
  printf '   Top PGA:\n   %-8s %-6s %-18s %-9s %9s %9s %9s %-24s %s\n' "SPID" "SID" "USUARIO" "ESTADO" "ASIG MB" "USO MB" "LIBERABLE" "ORIGEN" "SQL (o previo)"
  grep '^@@PGAT|' "$dat" | cut -d'|' -f2- | head -6 | awk -F'|' -v H="$hostn" "$AWKLIB"'{ printf "   %-8s %-6s %-18.18s %-9s %9.0f %9.0f %9.0f %-24.24s %s\n", $1, $2, $3, $4, $5, $6, $7, norm($9), $10 }'
  tip "PGA alta en sesiones INACTIVE = memoria RETENIDA (cursores, colecciones PL/SQL, variables de paquete), no CPU." \
      "HugePages = paginas de 2 MB en vez de 4 KB para la SGA: menos 'indices' por proceso, SGA fija en RAM. La SGA debe caber completa; con AMM no es posible." \
      "Si se piensa en direct I/O (filesystemio_options=SETALL): la cache de Linux deja de ayudar; primero crecer la buffer cache y corregir los SQL de mas lectura."

  # ======================= BD-9 ESPACIO Y MANTENIMIENTO =======================
  subsec "BD-9  ESPACIO, LIMITES Y TAREAS EN CURSO"
  local tsz tus tp fra lim usd rec tm fm uf
  tsz=$(dk "$sid" TEMP_SIZE_MB); tus=$(dk "$sid" TEMP_USED_MB); tp=$(pctof "${tus:-0}" "${tsz:-0}")
  DKV["$sid|V:TEMP_PCT"]=$tp
  printf '   %-22s %s GB usados de %s GB (%s%%)\n' "TEMP" "$(div "${tus:-0}" 1024 1)" "$(div "${tsz:-0}" 1024 1)" "$tp"
  fge "$tp" 85 && add_find 2 "BD $sid: TEMP al $tp% (riesgo de ORA-01652). Ver sesiones que mas TEMP usan en BD-9."
  grep '^@@TMP|' "$dat" | head -3 | awk -F'|' '{printf "      SID %s (%s) SQL %s: %s MB en %s\n", $2, $3, $4, $6, $5}'
  if grep -q '^@@FRA|' "$dat"; then
    while IFS='|' read -r _ n lim usd rec; do
      fra=$(awk -v u="$usd" -v r="$rec" -v l="$lim" 'BEGIN{ if (l+0==0) print 0; else printf "%.0f", (u-r)*100/l }')
      printf '   %-22s %s%% neto (%s GB usados, %s GB recuperables, limite %s GB)  %s\n' "FRA $n" "$fra" "$usd" "$rec" "$lim" "$(sevtag "$(sev_hi "$fra" 85 95)")"
      DKV["$sid|V:FRA"]=$fra
      fge "$fra" 85 && add_find "$(sev_hi "$fra" 85 95)" "BD $sid: FRA al $fra% neto: si se llena, el archivado se detiene y la BD se congela (log file switch archiving needed)."
    done < <(grep '^@@FRA|' "$dat" | head -1)
  fi
  if grep -q '^@@ASMDG|' "$dat"; then
    printf '   %-22s %s\n' "ASM (uso)" "$(grep '^@@ASMDG|' "$dat" | awk -F'|' '{p=($4>0)?($4-$5)*100/$4:0; printf "%s%s %.0f%% (%s)", (NR>1?" | ":""), $2, p, $3}')"
    DKV["$sid|V:ASM_MAX"]=$(grep '^@@ASMDG|' "$dat" | awk -F'|' '{p=($4>0)?($4-$5)*100/$4:0; if (p>=m) {m=p; n=$2}} END{printf "%s %.0f", n, m}')
    while IFS='|' read -r _ n _ tm fm uf; do
      local ap; ap=$(pctof "$((tm - fm))" "$tm")
      if [ "${uf:-0}" -lt 0 ] 2>/dev/null; then add_find 3 "ASM: diskgroup $n con USABLE_FILE_MB negativo ($uf): no tolera la falla de un disco."
      elif fge "$ap" 90; then add_find 2 "ASM: diskgroup $n al $ap%."; fi
    done < <(grep '^@@ASMDG|' "$dat")
  fi
  printf '   %-22s %s cambios de log en la ultima hora (redo logs de %s MB)\n' "Redo" "$(dk "$sid" LOGSW_1H)" "$(dk "$sid" REDO_MB)"
  [ "$(dk "$sid" LOGSW_1H)" -gt 30 ] 2>/dev/null && add_find 2 "BD $sid: $(dk "$sid" LOGSW_1H) cambios de redo log en 1 hora (>30): redo pequeno o carga masiva de DML."
  printf '   %-22s processes %s de %s (%s%%), sessions: ver BD-6b CONEXIONES Y LIMITE DE PROCESOS\n' "Limites" "$(dk "$sid" V:PROC_CUR)" "$(dk "$sid" V:PROC_LIM)" "$(dk "$sid" V:PROC_PCT)"
  local rman; rman=$(dk "$sid" RMAN_SES)
  printf '   %-22s %s\n' "Backup RMAN" "$( [ "${rman:-0}" -gt 0 ] 2>/dev/null && echo "EN CURSO ($rman sesiones activas)" || echo "sin backup activo")"
  DKV["$sid|V:RMAN"]=${rman:-0}
  grep -q '^@@DP|' "$dat" && printf '   %-22s %s\n' "Data Pump" "$(grep '^@@DP|' "$dat" | awk -F'|' '{printf "%s%s.%s %s %s (%s, grado %s)", (NR>1?"; ":""), $2, $3, $4, $5, $6, $7}')"
  if grep -q '^@@JOB|' "$dat"; then
    printf '   %-22s %s\n' "Jobs en ejecucion" "$(grep '^@@JOB|' "$dat" | head -5 | awk -F'|' -v H="$hostn" "$AWKLIB"'{printf "%s%s.%s (inst %s, %s)", (NR>1?"; ":""), $2, $3, $5, hdur($6)}')"
    grep -q '^@@JOB|[^|]*|ORA\$AT_OS_OPT' "$dat" && add_find 1 "BD $sid: la recoleccion automatica de estadisticas esta corriendo (consume CPU/I/O)."
  fi
  # ---- querys que llevan mas de LONG_MIN corriendo: avance, cuanto falta y cuanto suele tardar
  # longq: 1 sid,serial|2 usuario|3 origen|4 sql_id|5 lleva|6 evento|7 fis/s|8 avance%|9 falta|10 operacion|11 promedio|12 ejecuciones|13 estimacion
  awk -F'|' -v lm="$((LONG_MIN * 60))" -v s="${secs:-1}" -v H="$hostn" "$AWKLIB"'
    $9+0 >= lm { r=$12/s; age=$9+0; av=($20+0>=2 && $21+0>0) ? $21/$20 : -1
      if ($16!="" && $18!="")  est="fin en ~" hdur($18) " (Oracle)"
      else if (av>0 && av>age) est="fin en ~" hdur(av-age) " (promedio)"
      else if (av>0)           est=sprintf("supera su promedio x%.0f", age/av)
      else                     est="sin referencia (1a ejec.)"
      printf "%s|%s|%s|%s|%d|%s|%.0f|%s|%s|%s|%.0f|%s|%s\n", $1 "," $2, $4, norm($5), $8, age, $11, r, $16, $18, $19, av, $20, est }' "$TMPD/long_$sid" | sort -t'|' -k5,5nr | head -10 > "$TMPD/longq_$sid"
  echo
  if [ -s "$TMPD/longq_$sid" ]; then
    local a b c d e g h
    printf '   %sQUERYS QUE LLEVAN MAS DE %s MIN CORRIENDO%s (ahora)\n' "$cB" "$LONG_MIN" "$cN"
    printf '   %-12s %-14s %-22s %-14s %8s %7s %8s %11s %-26s %7s  %s\n' "SID,SERIAL" "USUARIO" "ORIGEN" "SQL_ID" "LLEVA" "AVANCE" "FALTA" "SUELE TARDAR" "ESTIMACION" "FIS/s" "ESPERANDO"
    awk -F'|' -v rh="$READS_HI" "$AWKLIB"'
      { av=($8!="") ? $8 "%" : "-"; fa=($9!="") ? hdur($9) : "-"; su=($11+0>0) ? hdur($11) : "-"
        m=($7+0>=rh) ? "  <-- muchas lecturas" : ""
        printf "   %-12s %-14.14s %-22.22s %-14s %8s %7s %8s %11s %-26.26s %7s  %s%s\n", $1, $2, $3, $4, hdur($5), av, fa, su, $13, hn($7), cut($6,26), m }' "$TMPD/longq_$sid"
    DKV["$sid|V:LONG_N"]=$(wc -l < "$TMPD/longq_$sid" | tr -d ' ')
    IFS='|' read -r a b c d e _ _ g _ _ _ _ h < <(head -1 "$TMPD/longq_$sid")
    DKV["$sid|V:LONG1"]="SQL $d (SID $a, $b, origen $c) lleva $(hdur "$e")$( [ -n "$g" ] && echo ", avance $g%"); $h"
    add_find "$(awk -F'|' -v rh="$READS_HI" '$7+0>=rh {f=1} END{print (f ? 2 : 1)}' "$TMPD/longq_$sid")" "BD $sid: $(dk "$sid" V:LONG_N) query(s) llevan mas de $LONG_MIN min. La mas larga: ${DKV[$sid|V:LONG1]}."
    tip "AVANCE y FALTA vienen de V\$SESSION_LONGOPS: Oracle solo los informa en operaciones largas (full scan, sort, hash join, RMAN, estadisticas);" \
        "  un acceso por indice o un ciclo PL/SQL NO aparece ahi. SUELE TARDAR = tiempo total / ejecuciones del SQL en V\$SQLSTATS (promedio)." \
        "Si una sesion 'supera su promedio' muchas veces: cambio de plan, mas datos que lo normal o esta bloqueada (ver ESPERANDO)."
  else
    printf '   Querys con mas de %s min corriendo: ninguna en este instante.\n' "$LONG_MIN"
  fi
  if grep -q '^@@LOP|' "$dat"; then
    awk -F'|' 'FILENAME==ARGV[1] { split($1,x,","); s[x[1]]=1; next } $1=="@@LOP" && !($2 in s)' "$TMPD/longq_$sid" "$dat" | head -5 > "$TMPD/lop_$sid"
    if [ -s "$TMPD/lop_$sid" ]; then
      echo "   Otras operaciones largas con avance (RMAN, estadisticas, procesos internos):"
      awk -F'|' -v H="$hostn" "$AWKLIB"'{printf "      SID %s %-12.12s %-30.30s %-26.26s %5.1f%%  lleva %s, faltan %s  SQL %s\n", $2, $3, $4, $5, $6, hdur($7), hdur($8), $9}' "$TMPD/lop_$sid"
    fi
  fi
  [ "${rman:-0}" -gt 0 ] 2>/dev/null && add_find 1 "BD $sid: backup RMAN en curso ($rman sesiones): explica I/O y algo de CPU."
  grep -q '^@@DP|' "$dat" && add_find 1 "BD $sid: Data Pump en ejecucion (consume I/O y CPU)."

  # Alert log (ya leido por alert_scan al inicio de la seccion de la BD)
  local alert nkill kq kqn kqc w
  alert=$(dk "$sid" V:ALERT_FILE)
  subsec "BD-10 ALERT LOG (errores de los ultimos 60 min)"
  if [ "$(dk "$sid" V:ALERT_OK)" = 1 ]; then
    if [ -s "$TMPD/alert_$sid" ]; then
      nkill=$(dk "$sid" V:NKILL)
      DKV["$sid|V:ALERT_TXT"]=$(grep -v '^KILL SESSION|' "$TMPD/alert_$sid" | head -4 | awk -F'|' '{printf "%s%s x%s", (NR>1?", ":""), $1, $2}')
      [ -z "${DKV[$sid|V:ALERT_TXT]}" ] && DKV["$sid|V:ALERT_TXT"]="sin errores ORA- en 60 min"
      [ -n "$nkill" ] && DKV["$sid|V:ALERT_TXT"]="${DKV[$sid|V:ALERT_TXT]} | $nkill KILL SESSION (informativo)"
      # severidad del alert para el resumen: solo errores (los KILL SESSION son informativos)
      DKV["$sid|V:ALERT_SEV"]=$(awk -F'|' '$1 ~ /^ORA-(00600|07445|04031|04030|00257|04036|00020|00018|19809|19815)$/ {m=3}
        $1 ~ /^ORA-(00060|01555|01652|04021|12519|12520)$/ || $1 ~ /^(Checkpoint|cannot)/ {if (m<2) m=2}
        $1 ~ /^(ORA-|TNS-)/ {if (m<1) m=1} END{print m+0}' "$TMPD/alert_$sid")
      awk -F'|' '{ if ($1=="KILL SESSION") $4="(informativo: sesiones terminadas a pedido del cliente/DBA, no es un error de la BD)"
                   else if ($1=="ORA-00020") $4="maximo de procesos alcanzado: conexiones RECHAZADAS (ver BD-6b)"
                   printf "   %-24s x%-4s ultima %-8s %s\n", $1, $2, $3, $4 }' "$TMPD/alert_$sid"
      if [ -n "$nkill" ]; then
        IFS='|' read -r kq kqc <<< "$(dk "$sid" V:KILL_REQ_TOP)"; kqn=$(dk "$sid" V:KILL_REQ_N)
        w="$(awk -v n="$nkill" 'BEGIN{printf "%.1f", n/60}') por minuto"
        [ -n "$(dk "$sid" V:KILL_REASON)" ] && w="$w | motivo: $(dk "$sid" V:KILL_REASON)"
        if [ -n "$kq" ]; then
          w="$w | solicitadas por $kqn proceso(s); el principal (ospid $kq) hizo $kqc"
          fge "$(pctof "$kqc" "$nkill")" 80 && fge "$nkill" 20 && w="$w -> parece un job o script automatico"
        fi
        wrapp "      KILL SESSION: " "        " "$w."
      fi
      grep -qE '^ORA-(00600|07445|04031|04030|00257|04036|00020|00018|19809|19815)\|' "$TMPD/alert_$sid" && \
        add_find 3 "BD $sid: errores graves en el alert log en la ultima hora: $(grep -E '^ORA-(00600|07445|04031|04030|00257|04036|00020|00018|19809|19815)\|' "$TMPD/alert_$sid" | awk -F'|' '{printf "%s%s (x%s)", (NR>1?", ":""), $1, $2}')."
      grep -qE '^ORA-(00060|01555|01652|04021|12519|12520)\|' "$TMPD/alert_$sid" && \
        add_find 2 "BD $sid: en el alert log (ultima hora): $(grep -E '^ORA-(00060|01555|01652|04021|12519|12520)\|' "$TMPD/alert_$sid" | awk -F'|' '{printf "%s%s (x%s)", (NR>1?", ":""), $1, $2}'). (00060=deadlock de la aplicacion, 01555=undo, 01652=TEMP)."
      [ -n "$nkill" ] && add_find 1 "BD $sid: $nkill KILL SESSION en la ultima hora (informativo: terminaciones solicitadas por el cliente/DBA; no son errores)."
      grep -qE '^(Checkpoint not complete|cannot allocate new log)\|' "$TMPD/alert_$sid" && add_find 2 "BD $sid: 'Checkpoint not complete / cannot allocate new log' en el alert: redo logs pequenos o DBWR lento (la BD se pausa)."
    else
      echo "   Sin errores ORA-/TNS- en la ultima hora."; DKV["$sid|V:ALERT_TXT"]="sin errores en 60 min"; DKV["$sid|V:ALERT_SEV"]=0
    fi
  else
    echo "   No se pudo leer $alert (permisos o ruta)."; DKV["$sid|V:ALERT_TXT"]="no se pudo leer el alert log"; DKV["$sid|V:ALERT_SEV"]=1
  fi
}

# =============================================================================
#  VEREDICTO (cruza SO + BD, arma causas, acciones y la verificacion cruzada)
# =============================================================================
verdict_compute() {
  local overall=0 s i sid topi="" topc=0 c share w cause=()
  CAUSE_T=(); CAUSE_S=()
  local sql conc cev io aw awsrc appl clu cmt ori msg sn a b pf q

  # ---------------- hallazgos del SO ----------------
  [ "${OS[SEV_CPU]}" -ge 2 ] && add_find "${OS[SEV_CPU]}" "CPU del servidor: ${OS[CPU_BUSY]}% usada, cola ${OS[RUNQ_RATIO]} procesos por CPU (${NCPU} CPUs)."
  [ "${OS[SEV_STEAL]}" -ge 2 ] && add_find "${OS[SEV_STEAL]}" "Steal ${OS[CPU_STEAL]}%: el hipervisor (OCI/VMware) no le entrega CPU a esta VM. Escalar a plataforma."
  [ "${OS[SEV_MEM_AVAIL]}" -ge 2 ] && add_find "${OS[SEV_MEM_AVAIL]}" "Memoria disponible baja: $(div "${OS[MEM_AVAIL_MB]}" 1024 1) GB = ${OS[MEM_AVAIL_EFF_PCT]}% de la memoria fuera de HugePages."
  [ "${OS[SEV_SWAP]}" -ge 2 ] && add_find "${OS[SEV_SWAP]}" "Actividad de swap: ${OS[SWAP_RATE]} paginas/s. El servidor esta paginando: todo se vuelve lento."
  fge "${OS[SCAN_DIRECT_S]}" 1 && add_find 2 "Reclamo directo de memoria (${OS[SCAN_DIRECT_S]} pag/s): los procesos se frenan liberando memoria."
  fge "${OS[KSWAPD_CPU]}" 20 && add_find 2 "kswapd consume ${OS[KSWAPD_CPU]}% de CPU: presion de memoria."
  [ "${OS[SEV_PT]}" = 2 ] && add_find 2 "Tablas de paginas de $(div "${OS[PAGETABLES_MB]}" 1024 1) GB sin HugePages: la memoria compartida ($(div "${OS[SHMEM_MB]}" 1024 1) GB, normalmente la SGA) se mapea en paginas de 4 KB en cada proceso."
  fge "${OS[SWAP_AWAIT]}" "$AWAIT_WARN" && add_find 2 "Disco de swap ${OS[SWAP_AWAIT_DEV]} a ${OS[SWAP_AWAIT]} ms: consecuencia del paginado (los datafiles van a ${OS[DISK_MAX_AWAIT]} ms)."
  [ "${OS[SEV_THP]}" = 2 ] && add_find 2 "Transparent HugePages en 'always': Oracle recomienda 'never' (pausas y CPU de kernel)."
  fge "${OS[HP_UNUSED_MB]:-0}" 2048 && [ "${#DB_SIDS[@]}" -gt 0 ] && add_find 1 "HugePages sin usar: $(div "${OS[HP_UNUSED_MB]}" 1024 1) GB reservados que ninguna SGA ocupa (memoria perdida para el SO y la PGA)."
  [ "${OS[SEV_AWAIT]}" -ge 2 ] && add_find "${OS[SEV_AWAIT]}" "Latencia de disco alta: ${OS[DISK_MAX_AWAIT]} ms en ${OS[DISK_MAX_AWAIT_DEV]}."
  [ "${OS[SEV_IOW]}" -ge 2 ] && add_find "${OS[SEV_IOW]}" "iowait ${OS[CPU_IOW]}%: procesos esperando disco."
  [ "${OS[D_NFS]:-0}" -gt 0 ] && add_find 3 "${OS[D_NFS]} procesos detenidos en NFS (estado D)."
  while IFS='|' read -r a _ _ _ b; do s=$(sev_hi "$b" $FS_WARN $FS_CRIT); [ "$s" -ge 2 ] && add_find "$s" "Filesystem $a al $b%."; done < "$TMPD/fs"
  # PSI y OOM killer: evidencia directa de que los procesos se frenan o mueren por falta de recurso
  if [ "${OS[PSI]}" = 1 ]; then
    if fge "${OS[PSI_MEMORY_FULL]:-0}" 5; then add_find 3 "PSI memoria: TODOS los procesos estuvieron frenados por falta de memoria el ${OS[PSI_MEMORY_FULL]}% del tiempo medido."
    elif fge "${OS[PSI_MEMORY_SOME]:-0}" "$PSI_MEM_WARN"; then add_find 2 "PSI memoria: hubo procesos frenados por falta de memoria el ${OS[PSI_MEMORY_SOME]}% del tiempo medido."; fi
    fge "${OS[PSI_IO_SOME]:-0}" "$PSI_IO_WARN" && add_find 2 "PSI I/O: hubo procesos frenados esperando disco el ${OS[PSI_IO_SOME]}% del tiempo medido."
    fge "${OS[PSI_CPU_SOME]:-0}" "$PSI_CPU_WARN" && add_find 2 "PSI CPU: hubo procesos esperando turno de CPU el ${OS[PSI_CPU_SOME]}% del tiempo medido (hay fila)."
  fi
  if [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null; then
    add_find 3 "OOM killer: el kernel MATO ${OS[OOM_D]} proceso(s) por falta de memoria DURANTE la medicion."
    add_next "Que proceso mato el kernel por memoria: dmesg -T | grep -i -E 'out of memory|killed process' | tail -5"
  elif [ "${OS[OOM_T]:-0}" -gt 0 ] 2>/dev/null; then
    add_find 1 "OOM killer: ${OS[OOM_T]} proceso(s) terminados por falta de memoria desde el arranque del servidor (dmesg -T | grep -i 'killed process')."
  fi

  # ---------------- hallazgos por BD ----------------
  for sid in "${DB_SIDS[@]}"; do
    c=$(awk -F'|' -v s="$(echo "$sid" | tr '[:upper:]' '[:lower:]')" '($3=="DBFG"||$3=="DBBG") && tolower($4)==s {t+=$6} END{printf "%.0f", t}' "$TMPD/procs")
    DKV["$sid|V:OSCPU"]=$c
    [ "$c" -ge "$topc" ] && { topc=$c; topi=$sid; }
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    [ "$(dk "$sid" V:SEV_AAS)" -ge 2 ] 2>/dev/null && add_find "$(dk "$sid" V:SEV_AAS)" "BD $sid: $(dk "$sid" V:AAS) sesiones activas promedio para $(dk "$sid" V:CPUC) CPUs ($(dk "$sid" V:RATIO) por CPU)."
    fge "$(dk "$sid" V:LOGONS)" $LOGON_WARN && add_find 2 "BD $sid: $(dk "$sid" V:LOGONS) conexiones nuevas por segundo$( [ "${OS[YOUNG_FG]:-0}" -gt 0 ] && echo " (${OS[YOUNG_FG]} procesos de sesion con <60 s de vida)"). Tormenta de logons: revisar pools de conexion."
    fge "$(dk "$sid" V:HPARSE)" $HPARSE_WARN && add_find 2 "BD $sid: $(dk "$sid" V:HPARSE) hard parses/s: SQL sin variables bind (CPU y contencion en shared pool)."
    [ -n "$(dk "$sid" V:ASH_PHV)" ] && add_find 2 "BD $sid: SQL con mas de un plan en los ultimos $ASH_MIN min: $(dk "$sid" V:ASH_PHV). Posible cambio de plan."
    [ -n "$(dk "$sid" V:BLK)" ] && add_find "$( [ "$(dk "$sid" V:BLK_N)" -ge 3 ] 2>/dev/null && echo 3 || echo 2)" "BD $sid: BLOQUEO: $(dk "$sid" V:BLK)."
    [ "$(dk "$sid" V:SPIN)" -gt 0 ] 2>/dev/null && add_find 2 "BD $sid: $(dk "$sid" V:SPIN) proceso(s) con >40% de CPU figuran esperando '$(dk "$sid" V:SPIN_EV)': es spin de mutex/latch (gastan CPU compitiendo por el mismo SQL/objeto)."
  done
  share=${OS[DB_SHARE]:-0}
  # CPU por instancia (todas las del servidor, diagnosticadas o no)
  local otop otopc ishare oshare
  awk -F'|' '($3=="DBFG"||$3=="DBBG") {c[$4]+=$6} END {for (k in c) printf "%s|%.0f\n", k, c[k]}' "$TMPD/procs" | sort -t'|' -k2,2nr > "$TMPD/instcpu"
  IFS='|' read -r otop otopc < <(head -1 "$TMPD/instcpu")
  ishare=$(pctof "$topc" "${OS[PROC_CPU]}"); oshare=$(pctof "${otopc:-0}" "${OS[PROC_CPU]}")
  local otop_in=0; for sid in "${DB_SIDS[@]}"; do [ "$(echo "$sid" | tr '[:upper:]' '[:lower:]')" = "$(echo "$otop" | tr '[:upper:]' '[:lower:]')" ] && otop_in=1; done
  if [ -n "$otop" ] && [ "$otop_in" = 0 ] && fge "$oshare" 30 && flt "$ishare" "$oshare"; then
    add_find "$( [ "${OS[SEV_CPU]}" -ge 2 ] && echo 2 || echo 1)" "La instancia $otop (NO diagnosticada) usa $(div "$otopc" 100 2) CPUs ($oshare% del uso), mas que la diagnosticada. Para analizarla: export ORACLE_SID=$otop ; ./diag_consumo.sh"
  fi

  # ---------------- CAUSAS (de la mas grave a la menos) ----------------
  [ "${OS[D_NFS]:-0}" -gt 0 ] && addc 3 "NFS con procesos colgados en estado D: el load sube sin consumo de CPU. Revisar el servidor NFS / la red."
  if [ "${OS[SEV_CPU]}" -ge 2 ]; then
    if [ -n "$otop" ] && [ "$otop_in" = 0 ] && fge "$oshare" 30 && flt "$ishare" "$oshare"; then
      addc "${OS[SEV_CPU]}" "CPU saturada por la instancia $otop ($(div "$otopc" 100 1) CPUs, $oshare% del uso), que NO es la diagnosticada. Repetir el diagnostico sobre ella:  export ORACLE_SID=$otop ; ./diag_consumo.sh"
      add_next "Diagnosticar la instancia que consume la CPU:  export ORACLE_SID=$otop ; ./diag_consumo.sh"
      add_action "${OS[SEV_CPU]}" "Diagnosticar la instancia $otop, que es la que consume la CPU" "DBA" "inmediato" "export ORACLE_SID=$otop ; ./diag_consumo.sh"
    elif fge "$ishare" 50 && [ -n "$topi" ] && [ -n "$(dk "$topi" INSTANCE)" ]; then
      sql=$(dk "$topi" V:CPUSQL); [ -z "$sql" ] && sql=$(dk "$topi" V:TOPSQL)
      ori=$(sql_origin "$topi" "$sql")
      msg="CPU saturada por la BD $topi ($(div "$topc" 100 1) CPUs de $NCPU)."
      if [ -n "$(dk "$topi" V:CPUSQL)" ]; then
        msg="$msg El SQL que mas CPU consume es $sql: $(div "$(dk "$topi" V:CPUSQL_CPUS)" 1 2) CPUs, $(hnum "$(dk "$topi" V:CPUSQL_EXS)") ejec/s, $(hnum "$(dk "$topi" V:CPUSQL_GETS)") gets/ejec${ori:+, origen $ori}."
      elif [ -n "$sql" ]; then
        msg="$msg SQL principal: $sql${ori:+ (origen $ori)}."
      fi
      w=$(printf '%s' "$(dk "$topi" V:ASH_PHV)" | grep -o "$sql ([0-9]* planes)" | head -1)
      w=${w#* (}; w=${w%)}
      [ -n "$w" ] && msg="$msg OJO: ese SQL uso $w en los ultimos $ASH_MIN min -> posible cambio de plan."
      conc=$(dk "$topi" "V:PCT_Concurrency"); cev=$(awk -F'|' '$3=="Concurrency" {print $2; exit}' "$TMPD/evt_$topi" 2>/dev/null)
      if fge "${conc:-0}" 20; then
        msg="$msg Ademas ${conc}% del tiempo en concurrencia ('$cev'): muchas sesiones sobre el mismo SQL; el spin de mutex tambien quema CPU."
      elif [ "$(dk "$topi" V:SPIN)" -gt 0 ] 2>/dev/null; then
        msg="$msg En el cruce, $(dk "$topi" V:SPIN) proceso(s) con alto CPU figuran en '$(dk "$topi" V:SPIN_EV)': spin de mutex por ejecucion concurrente del mismo SQL."
      fi
      addc "${OS[SEV_CPU]}" "$msg"
      fge "$(dk "$topi" V:LOGONS)" $LOGON_WARN && addc 2 "Agravante en $topi: $(dk "$topi" V:LOGONS) conexiones nuevas/s$( [ "${OS[YOUNG_FG]:-0}" -gt 0 ] && echo " (${OS[YOUNG_FG]} procesos de sesion con menos de 60 s)"). Cada conexion crea un proceso y gasta CPU: revisar los pools de conexion (ver conexiones por origen en SIGUIENTES PASOS)."
    else
      addc "${OS[SEV_CPU]}" "CPU saturada por procesos FUERA de la BD: '${OS[TOPCAT]}' usa ${OS[TOPCAT_CPUS]} CPUs (${OS[TOPCAT_PCT]}% del uso). Escalar al dueno de ese proceso."
      add_action "${OS[SEV_CPU]}" "Revisar el proceso externo '${OS[TOPCAT]}' que usa ${OS[TOPCAT_CPUS]} CPUs (${OS[TOPCAT_PCT]}% del uso)" "Dueno de ese proceso" "inmediato" "ps -o pid,ppid,user,lstart,etime,args -p ${OS[TOPCAT_PID]:-<PID>}"
      add_next "Identificar el proceso externo: ps -o pid,ppid,user,lstart,etime,args -p ${OS[TOPCAT_PID]:-<PID>}   (mas PIDs en [2] top de procesos)"
    fi
  fi
  for sid in "${DB_SIDS[@]}"; do
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    io=$(dk "$sid" "V:PCT_User I/O")
    # capacidad de la BD: AAS cerca o por encima de CPU_COUNT (si la CPU del SO no lo explico ya)
    local capmsg="" capsev
    capsev=$(dk "$sid" V:SEV_AAS)
    if [ "${capsev:-0}" -ge 2 ] 2>/dev/null && ! { [ "${OS[SEV_CPU]}" -ge 2 ] && [ "$sid" = "$topi" ]; }; then
      sql=$(dk "$sid" V:CPUSQL); [ -z "$sql" ] && sql=$(dk "$sid" V:TOPSQL); ori=$(sql_origin "$sid" "$sql")
      capmsg="La BD $sid esta al $(awk -v r="$(dk "$sid" V:RATIO)" 'BEGIN{printf "%.0f", r*100}')% de su capacidad: $(dk "$sid" V:AAS) sesiones activas en promedio para $(dk "$sid" V:CPUC) CPUs ($(dk "$sid" V:CLS_TXT))."
      if [ -n "$(dk "$sid" V:CPUSQL)" ]; then
        capmsg="$capmsg Lo que mas CPU consume: SQL $sql ($(div "$(dk "$sid" V:CPUSQL_CPUS)" 1 2) CPUs, $(hnum "$(dk "$sid" V:CPUSQL_GETS)") bloques por ejecucion${ori:+, origen $ori})."
      elif [ -n "$sql" ]; then capmsg="$capmsg SQL principal: $sql${ori:+ (origen $ori)}."; fi
      [ -n "$(dk "$sid" V:ORI_TXT)" ] && capmsg="$capmsg Carga por aplicacion: $(dk "$sid" V:ORI_TXT)."
      if fge "$(dk "$sid" V:PCT_CPU)" "${io:-0}"; then addc "$capsev" "$capmsg"; capmsg=""; fi
    fi
    if ! fge "$(dk "$sid" V:RATIO)" 0.5 && [ "${OS[SEV_CPU]}" -lt 2 ] && [ "${OS[SEV_IO]}" -lt 2 ]; then continue; fi
    if [ -n "$(dk "$sid" V:LAT_READ)" ]; then aw=$(dk "$sid" V:LAT_READ); awsrc="lectura de 1 bloque vista por la BD"
    else aw=${OS[DISK_MAX_AWAIT]}; awsrc="disco ${OS[DISK_MAX_AWAIT_DEV]:-?} en el SO"; fi
    if fge "${io:-0}" 25 || { [ "${OS[SEV_IO]}" -ge 2 ] && [ "$sid" = "$topi" ]; }; then
      sql=$(dk "$sid" V:IOSQL); [ -z "$sql" ] && sql=$(dk "$sid" V:TOPSQL); ori=$(sql_origin "$sid" "$sql")
      if fge "$aw" $AWAIT_WARN; then
        addc "$(maxsev 2 "${OS[SEV_AWAIT]}")" "I/O en $sid (${io}% del tiempo de la BD) con DISCO LENTO: latencia ${aw} ms (${awsrc}). Revisar el almacenamiento/volumen y quien mas lo usa (backup, copias)."
        add_next "Latencia por disco en vivo: iostat -xm 2 5   (o los archivos de OSWatcher del periodo)"
      elif [ -n "$sql" ]; then
        if [ -n "$(dk "$sid" V:IOSQL_FIS)" ] && [ "$sql" = "$(dk "$sid" V:IOSQL)" ]; then
          w="SQL $sql lee $(hnum "$(dk "$sid" V:IOSQL_FIS)") bloques/s de disco = $(hnum2 "$(dk "$sid" V:IOSQL_MIN)") por minuto ($(dk "$sid" V:IOSQL_GBMIN) GB/min); $(hnum "$(dk "$sid" V:IOSQL_FPE)") por ejecucion y $(hcnt "$(dk "$sid" V:IOSQL_EXT)") ejecuciones${ori:+ (origen $ori)}"
        else
          w="SQL $sql${ori:+ (origen $ori)}"
        fi
        addc 2 "I/O en $sid (${io}% del tiempo de la BD) con el disco respondiendo bien (${aw} ms, ${awsrc}): el problema es la CANTIDAD de lecturas, no el disco. $w -> revisar plan e indices."
      fi
    fi
    [ -n "$capmsg" ] && addc "$capsev" "$capmsg"
    appl=$(dk "$sid" V:PCT_Application); clu=$(dk "$sid" V:PCT_Cluster); cmt=$(dk "$sid" V:PCT_Commit); conc=$(dk "$sid" V:PCT_Concurrency)
    fge "${appl:-0}" 20 && [ "$(dk "$sid" V:NBLK)" = 0 ] && addc 2 "$sid: ${appl}% del tiempo en bloqueos de aplicacion durante la medicion, aunque ahora no hay bloqueador activo."
    fge "${clu:-0}" 25 && addc 2 "$sid: ${clu}% del tiempo en RAC/interconnect (gc): los mismos datos se usan desde ambos nodos. Revisar afinidad de servicios por nodo."
    fge "${cmt:-0}" 20 && addc 2 "$sid: ${cmt}% del tiempo en commits (log file sync ${DKV[$sid|V:LAT_LFS]:-?} ms, escritura de redo ${DKV[$sid|V:LAT_LGWR]:-?} ms) con $(hnum "$(dk "$sid" V:COMMITS)") commits/s. Si la escritura de redo es lenta (>5 ms): disco de redo; si es rapida: demasiados commits."
    if fge "${conc:-0}" 25 && [ "${OS[SEV_CPU]}" -lt 2 ]; then
      cev=$(awk -F'|' '$3=="Concurrency" {print $2; exit}' "$TMPD/evt_$sid" 2>/dev/null)
      addc 2 "$sid: ${conc}% del tiempo en concurrencia ('$cev'): muchas sesiones compitiendo por el mismo SQL u objeto."
    fi
  done
  for sid in "${DB_SIDS[@]}"; do
    if [ -z "$(dk "$sid" INSTANCE)" ]; then
      if [ "${DB_RC1[$sid]}" = 124 ] || [ "${DB_RC1[$sid]}" = 137 ]; then
        addc 3 "La BD $sid NO RESPONDE a consultas simples: posible BD colgada. Ver su seccion en el detalle."
        add_action 3 "BD $sid sin respuesta: conectar en modo preliminar y revisar el alert log; hanganalyze solo si el DBA lider lo decide" "DBA" "inmediato" "sqlplus -prelim / as sysdba"
      else
        addc 2 "No se pudo consultar la BD $sid${DKV[$sid|V:CONN_ERR]:+ (${DKV[$sid|V:CONN_ERR]})}: el diagnostico es SOLO del sistema operativo (ejecutar como el dueno del ORACLE_HOME, normalmente oracle, o revisar DIAG_CONNECT)."
      fi
      continue
    fi
    if [ "$(dk "$sid" V:NBLK)" -gt 0 ] 2>/dev/null; then
      addc "$( { [ "$(dk "$sid" V:BLK_N)" -ge 3 ] || [ "$(dk "$sid" V:BLK_MX)" -ge 300 ]; } 2>/dev/null && echo 3 || echo 2)" "BLOQUEO en $sid: $(dk "$sid" V:BLK). Un bloqueador INACTIVE = la aplicacion dejo una transaccion abierta sin COMMIT."
      add_next "Detalle del bloqueador en $sid: SELECT inst_id, sid, serial#, username, status, machine, module, sql_id, prev_sql_id, last_call_et FROM gv\$session WHERE inst_id||':'||sid = '$(dk "$sid" V:BLK_SID)';"
    fi
    if [ -n "$(dk "$sid" V:ORA20)" ] || fge "$(dk "$sid" V:PROC_MAXPCT)" 98 || fge "$(dk "$sid" V:PROC_PCT)" "$PROC_CRIT"; then
      msg="Conexiones de $sid al limite: processes $(dk "$sid" V:PROC_CUR) de $(dk "$sid" V:PROC_LIM) ($(dk "$sid" V:PROC_PCT)%), maximo desde el arranque $(dk "$sid" V:PROC_MAX)."
      [ -n "$(dk "$sid" V:ORA20)" ] && msg="$msg En la ultima hora se llego al limite y se RECHAZARON conexiones (ORA-00020 x$(dk "$sid" V:ORA20), ultima a las $(dk "$sid" V:ORA20_T))."
      [ "${DKV[$sid|V:INA_N]:-0}" -ge 50 ] && msg="$msg $(dk "$sid" V:INA_N) de $(dk "$sid" SES_USER) sesiones estan INACTIVE ($(dk "$sid" V:INA_OLD) hace mas de $INACT_MIN min; principal: $(dk "$sid" V:INA_TOP))."
      [ -n "$(dk "$sid" V:POOL_TOP)" ] && msg="$msg Pools grandes y ociosos: $(dk "$sid" V:POOL_TOP)."
      if [ "${DKV[$sid|V:KILLABLE]:-0}" -gt 0 ]; then
        msg="$msg Cerrar las INACTIVE de mas de $INACT_MIN min sin transaccion liberaria $(dk "$sid" V:KILLABLE) procesos (bajaria a $(dk "$sid" V:PROC_AFTER_PCT)%)."
      elif [ "${DKV[$sid|V:KILLABLE5]:-0}" -gt 0 ]; then
        msg="$msg No hay inactivas de mas de $INACT_MIN min; inactivas sin transaccion de mas de 15 min: $(dk "$sid" V:KILLABLE15), de mas de 5 min: $(dk "$sid" V:KILLABLE5) (processes bajaria a $(dk "$sid" V:PROC_AFTER5_PCT)%)."
      fi
      fge "$(dk "$sid" V:YOUNG_PCT)" 70 && msg="$msg El $(dk "$sid" V:YOUNG_PCT)% de las sesiones tiene menos de 1 hora: las conexiones se renuevan sin parar."
      if fge "${DKV[$sid|V:NKILL]:-0}" 60; then
        msg="$msg Pero ya se terminaron $(dk "$sid" V:NKILL) sesiones en la ultima hora y processes sigue alto: las aplicaciones reconectan. La solucion de fondo es el tamano de los pools de conexion."
      else
        msg="$msg Ajustar los pools de conexion antes de subir PROCESSES."
      fi
      addc "$( [ -n "$(dk "$sid" V:ORA20)" ] && echo 3 || echo 2)" "$msg"
    fi
    # ciclo "matar -> reconectar": muchos KILL SESSION y aun asi conexiones nuevas
    if fge "${DKV[$sid|V:NKILL]:-0}" 60 && { fge "${OS[YOUNG_FG]:-0}" 10 || fge "$(dk "$sid" NEW_15M)" 20; }; then
      add_find 2 "BD $sid: se terminaron $(dk "$sid" V:NKILL) sesiones en la ultima hora ($(awk -v n="$(dk "$sid" V:NKILL)" 'BEGIN{printf "%.1f", n/60}')/min) y aun asi hay ${OS[YOUNG_FG]:-0} procesos de sesion con menos de 60 s y $(dk "$sid" NEW_15M) conexiones nuevas en 15 min$( [ -n "$(dk "$sid" V:NEW15_TOP)" ] && echo " (principal: $(dk "$sid" V:NEW15_TOP))"): ciclo matar -> reconectar. Matar sesiones de un pool no baja 'processes' de forma sostenida."
    fi
    if fge "$(dk "$sid" V:FRA)" 95; then
      addc 3 "FRA de $sid llena ($(dk "$sid" V:FRA)% neto): el archivado puede detener la BD."
      add_next "Uso de la FRA en $sid: SELECT * FROM v\$recovery_area_usage;  (respaldar/depurar archivelogs segun la politica)"
    fi
  done
  if [ "${OS[PAGING]}" = 1 ] || [ "${OS[SEV_MEM_AVAIL]}" -ge 3 ] || [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null; then
    msg="El servidor esta PAGINANDO: swap ${OS[SWAP_RATE]} pag/s, kswapd ${OS[KSWAPD_CPU]}% de una CPU, fallos mayores ${OS[MAJFLT_S]}/s ($(div "${OS[MEM_AVAIL_MB]}" 1024 1) GB disponibles)."
    [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null && msg="FALTA MEMORIA: el kernel mato ${OS[OOM_D]} proceso(s) (OOM killer) durante la medicion. $msg"
    if [ "${OS[HP_TOTAL]:-0}" = 0 ] && fge "${OS[SHMEM_MB]}" 4096; then
      msg="$msg Causa probable: la SGA (~$(div "${OS[SHMEM_MB]}" 1024 0) GB en memoria compartida) NO usa HugePages -> $(div "${OS[PAGETABLES_MB]}" 1024 1) GB en tablas de paginas."
      add_next "Memoria compartida por instancia (SGA) para dimensionar HugePages: ipcs -m   y en cada BD: SELECT ROUND(SUM(value)/1024/1024/1024,1) sga_gb FROM v\$sga;"
    fi
    fge "${OS[SWAP_AWAIT]}" "$AWAIT_WARN" && msg="$msg El disco de swap responde a ${OS[SWAP_AWAIT]} ms y frena a los procesos que paginan."
    if fge "${OS[SWAP_AWAIT]}" "$AWAIT_CRIT" || fge "${OS[KSWAPD_CPU]}" 50 || fge "${OS[SWAP_RATE]}" "$SWAP_CRIT" || [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null; then addc 3 "$msg"; else addc "$(maxsev 2 "${OS[SEV_MEM]}")" "$msg"; fi
    add_next "Procesos con mas memoria en swap: grep VmSwap /proc/[0-9]*/status 2>/dev/null | sort -t: -k3 -n | tail -10"
  fi
  # I/O visto desde el SO (aplica aunque no se haya analizado la BD)
  if [ "${OS[SEV_IOW]}" -ge 2 ] || [ "${OS[SEV_AWAIT]}" -ge 2 ]; then
    local rdp rdl rdm
    IFS='|' read -r rdp rdm rdl < <(awk -F'|' '{print $1 "|" $7+$8 "|" $14}' "$TMPD/procs" | sort -t'|' -k2,2nr | head -1)
    if [ "${OS[SEV_AWAIT]}" -ge 2 ]; then
      addc "${OS[SEV_AWAIT]}" "Disco de datos LENTO: ${OS[DISK_MAX_AWAIT]} ms en ${OS[DISK_MAX_AWAIT_DEV]}$(dlabel "${OS[DISK_MAX_AWAIT_DEV]}"). Revisar el almacenamiento y quien mas lo usa (mayor I/O: PID $rdp, $rdl, $rdm MB/s)."
    else
      addc 2 "Procesos esperando disco (iowait ${OS[CPU_IOW]}%, ${OS[BLK_AVG]} en estado D) con el disco respondiendo rapido (${OS[DISK_MAX_AWAIT]} ms): es VOLUMEN de lectura. Disco mas ocupado ${OS[DISK_MAX_UTIL_DEV]}$(dlabel "${OS[DISK_MAX_UTIL_DEV]}") al ${OS[DISK_MAX_UTIL]}%; mayor lector PID $rdp ($rdl, $rdm MB/s)."
    fi
  fi
  [ "${OS[SEV_STEAL]}" -ge 2 ] && addc "${OS[SEV_STEAL]}" "Steal ${OS[CPU_STEAL]}%: la plataforma de virtualizacion le quita CPU a la VM. No es la BD: escalar a infraestructura/OCI."
  while IFS='|' read -r a _ _ _ b; do fge "$b" $FS_CRIT && addc 3 "Filesystem $a al $b%: liberar espacio antes de que afecte a la BD (archivado, trazas, auditoria)."; done < "$TMPD/fs"

  # ---------------- PLAN DE ACCION: que hacer, quien, cuando y como VERIFICAR ----------------
  local o m pc
  [ "${OS[D_NFS]:-0}" -gt 0 ] && add_action 3 "Revisar el servidor NFS / la red: hay procesos colgados en NFS" "Infraestructura" "inmediato" "grep -w nfs /proc/mounts ; dmesg -T | grep -i 'nfs: server' | tail -5"
  for sid in "${DB_SIDS[@]}"; do
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    pf=$(dk "$sid" V:PASOS)
    [ "$(dk "$sid" V:NBLK)" -gt 0 ] 2>/dev/null && add_action 3 "Liberar el bloqueo en $sid: la sesion $(dk "$sid" V:BLK_SID) debe hacer COMMIT o ROLLBACK (KILL solo con autorizacion del cliente)" "Aplicacion + DBA" "inmediato" \
      "SELECT sid, serial#, username, status, machine, sql_id, prev_sql_id, last_call_et FROM gv\$session WHERE inst_id||':'||sid = '$(dk "$sid" V:BLK_SID)';"
    fge "$(dk "$sid" V:FRA)" 95 && add_action 3 "Liberar la FRA de $sid ($(dk "$sid" V:FRA)%): respaldar y depurar archivelogs segun la politica" "DBA" "inmediato" "SELECT * FROM v\$recovery_area_usage;"
    m=$(dk "$sid" V:SEV_AAS); [ "${m:-0}" -lt 2 ] 2>/dev/null && m=1
    sql=$(dk "$sid" V:CPUSQL)
    if [ -n "$sql" ] && { fge "$(dk "$sid" V:CPUSQL_CPUS)" 1 || fge "$(dk "$sid" V:CPUSQL_GETS)" 100000; }; then
      ori=$(sql_origin "$sid" "$sql")
      add_action "$m" "Optimizar SQL $sql${ori:+ ($ori)}: usa $(div "$(dk "$sid" V:CPUSQL_CPUS)" 1 1) CPUs y lee $(hnum "$(dk "$sid" V:CPUSQL_GETS)") bloques por ejecucion" "Desarrollo + DBA" "medio (indice o reescritura)" \
        "SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('$sql',NULL,'TYPICAL +PEEKED_BINDS'));"
    fi
    sql=$(dk "$sid" V:IOSQL)
    if [ -n "$sql" ] && [ "$sql" != "$(dk "$sid" V:CPUSQL)" ] && fge "$(dk "$sid" V:IOSQL_FIS)" 500; then
      ori=$(sql_origin "$sid" "$sql")
      add_action "$( { fge "$(dk "$sid" "V:PCT_User I/O")" 25 || fge "$(dk "$sid" V:IOSQL_FIS)" 5000; } && echo 2 || echo 1)" "Optimizar SQL $sql${ori:+ ($ori)}: lee de disco $(hnum2 "$(dk "$sid" V:IOSQL_MIN)") bloques por minuto ($(hnum "$(dk "$sid" V:IOSQL_FPE)") por ejecucion)" "Desarrollo + DBA" "bajo-medio (indice)" \
        "SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('$sql',NULL,'TYPICAL +PEEKED_BINDS'));"
    fi
    # procesos manuales o batch (SQL*Plus, migraciones, cargas) con mucho peso en la carga
    while IFS='|' read -r o _ pc m; do
      add_action 2 "Mover o limitar el proceso '$m' que corre desde $o ($pc% de la carga de la BD) a un horario sin pico" "Dueno del proceso / Operaciones" "bajo (reprogramar)" \
        "SELECT sid, serial#, username, program, module, sql_id, logon_time FROM v\$session WHERE status='ACTIVE' AND machine LIKE '$o%';"
    done < <(awk -F'|' '$3>=15 { m=tolower($4 " " $1); if (m ~ /sql\*plus|sqlplus|batch|migra|etl|carga|job|proceso|sqlldr|toad|developer/) print }' "$TMPD/orirank_$sid" 2>/dev/null | head -2)
    # consulta de conexiones por aplicacion (la version completa queda en el archivo de pasos)
    q="SELECT machine, COUNT(*) total, SUM(DECODE(status,'INACTIVE',1,0)) inactivas FROM v\$session WHERE type='USER' GROUP BY machine ORDER BY 2 DESC;"
    [ -n "$pf" ] && q="sqlplus / as sysdba @$pf   (consultas 2, 4 y 5: conexiones por aplicacion)"
    if [ "${DKV[$sid|V:INA_OLD]:-0}" -ge 50 ]; then
      add_action "$( { fge "$(dk "$sid" V:PROC_MAXPCT)" 98 || [ "$(dk "$sid" V:PROC_HOT)" = 1 ]; } && echo 2 || echo 1)" "Ajustar el pool de conexiones: $(dk "$sid" V:INA_OLD) sesiones inactivas hace mas de $INACT_MIN min (principal: $(dk "$sid" V:INA_TOP)) ocupan procesos y $(dk "$sid" V:INA_PGA) GB de PGA" "Desarrollo / Arquitectura" "bajo (configuracion del pool)" "$q"
    fi
    m=$( { [ -n "$(dk "$sid" V:ORA20)" ] || fge "$(dk "$sid" V:PROC_PCT)" "$PROC_CRIT"; } && echo 3 || echo 2)
    if [ "$(dk "$sid" V:PROC_HOT)" = 1 ] && [ -n "$(dk "$sid" V:POOL_TOP)" ]; then
      add_action "$m" "Reducir el tamano de los pools de conexion (minimo y maximo por pod): $(dk "$sid" V:POOL_TOP)" "Desarrollo / Arquitectura" "bajo (configuracion + despliegue)" "$q"
    fi
    if [ "$(dk "$sid" V:PROC_HOT)" = 1 ] && [ "${DKV[$sid|V:KILLABLE5]:-0}" -gt 0 ]; then
      if [ "${DKV[$sid|V:KILLABLE]:-0}" -gt 0 ]; then
        w="cerrar las $(dk "$sid" V:KILLABLE) sesiones INACTIVE de mas de $INACT_MIN min sin transaccion; processes bajaria de $(dk "$sid" V:PROC_PCT)% a $(dk "$sid" V:PROC_AFTER_PCT)%"
      else
        w="no hay inactivas de mas de $INACT_MIN min; con umbral de 15 min se liberan $(dk "$sid" V:KILLABLE15) y con 5 min $(dk "$sid" V:KILLABLE5) (processes a $(dk "$sid" V:PROC_AFTER5_PCT)%)"
      fi
      add_action "$m" "Alivio inmediato en $sid (con AUTORIZACION del cliente): $w" "Cliente (autoriza) + DBA" "inmediato (alivio temporal: el pool puede reconectar)" \
        "${pf:+sqlplus / as sysdba @$pf   (consultas 8 y 9: lista por usuario y comandos de referencia)}"
    fi
    { [ -n "$(dk "$sid" V:ORA20)" ] || fge "$(dk "$sid" V:PROC_MAXPCT)" 98; } && add_action 2 "Evitar ORA-00020 en $sid: processes llego a $(dk "$sid" V:PROC_MAX) de $(dk "$sid" V:PROC_LIM). Primero reducir conexiones ociosas (tamano de pools); si no alcanza, subir PROCESSES" "Arquitectura + DBA" "bajo (ventana si se sube el parametro)" \
      "SELECT resource_name, current_utilization, max_utilization, limit_value FROM v\$resource_limit WHERE resource_name IN ('processes','sessions');"
    fge "$(dk "$sid" V:LOGONS)" $LOGON_WARN && add_action 2 "Usar pool de conexiones: $(dk "$sid" V:LOGONS) conexiones nuevas por segundo en $sid" "Desarrollo" "bajo (configuracion)" \
      "SELECT machine, program, COUNT(*) nuevas FROM v\$session WHERE type='USER' AND logon_time > SYSDATE-5/1440 GROUP BY machine, program ORDER BY 3 DESC;"
    if [ -n "$(dk "$sid" V:ASH_PHV)" ]; then
      w=$(dk "$sid" V:ASH_PHV); w=${w%% *}
      add_action 2 "Validar el cambio de plan ($(dk "$sid" V:ASH_PHV)) y fijar el plan bueno (SQL Plan Baseline)" "DBA" "bajo" \
        "SELECT child_number, plan_hash_value, executions, ROUND(elapsed_time/1e3/NULLIF(executions,0)) ms_x_ejec, last_active_time FROM v\$sql WHERE sql_id='$w';"
    fi
    fge "$(dk "$sid" V:TEMP_PCT)" 85 && add_action 2 "TEMP de $sid al $(dk "$sid" V:TEMP_PCT)%: revisar la sesion que mas TEMP usa (BD-9)" "DBA" "inmediato" \
      "SELECT s.sid, s.username, u.sql_id, u.segtype, u.blocks FROM v\$tempseg_usage u, v\$session s WHERE s.saddr = u.session_addr ORDER BY u.blocks DESC;"
    case "$(dk "$sid" V:HP_VERDICT)" in
      VIABLE*) add_action "$( { [ "${OS[PAGING]}" = 1 ] || fge "${OS[PAGETABLES_MB]}" 4096; } && echo 2 || echo 1)" "Configurar HugePages para la SGA de $(dk "$sid" V:SGA_GB) GB: libera hasta ~$(dk "$sid" V:HP_FREEG) GB de RAM y fija la SGA en memoria" "DBA + Sistema operativo" "medio (ventana con reinicio)" "grep -i -E 'huge|pagetables' /proc/meminfo     (calculo exacto: hugepages_settings.sh, MOS 401749.1)" ;;
      NO\ VIABLE*) add_action 1 "Pasar $sid de AMM a ASMM para poder usar HugePages" "DBA" "medio (ventana con reinicio)" "SELECT name, display_value FROM v\$parameter WHERE name IN ('memory_target','sga_target','pga_aggregate_target');" ;;
    esac
  done
  if [ "${OS[PAGING]}" = 1 ] || [ "${OS[SEV_MEM_AVAIL]}" -ge 3 ] || [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null; then
    add_action 3 "Detener el paginado: liberar memoria ($( [ "${OS[HP_TOTAL]:-0}" = 0 ] && echo "HugePages para la SGA, ")limitar PGA, revisar procesos con mas memoria)" "DBA + Sistema operativo" "inmediato" "vmstat 2 5     (columnas si/so > 0 = paginando; top de memoria en [3] del detalle)"
  fi
  [ "${OS[SEV_AWAIT]}" -ge 2 ] && add_action "${OS[SEV_AWAIT]}" "Revisar el almacenamiento: ${OS[DISK_MAX_AWAIT_DEV]}$(dlabel "${OS[DISK_MAX_AWAIT_DEV]}") responde a ${OS[DISK_MAX_AWAIT]} ms" "Infraestructura / Storage" "inmediato" "iostat -xm 2 5     (columna await / r_await / w_await del disco ${OS[DISK_MAX_AWAIT_DEV]})"
  [ "${OS[SEV_STEAL]}" -ge 2 ] && add_action "${OS[SEV_STEAL]}" "Steal de ${OS[CPU_STEAL]}%: escalar a la plataforma de virtualizacion/OCI" "Infraestructura" "inmediato" "vmstat 2 5     (columna st)"
  while IFS='|' read -r a _ _ _ b; do fge "$b" $FS_CRIT && add_action 3 "Liberar espacio en el filesystem $a ($b%)" "DBA / Infraestructura" "inmediato" "du -xh $a 2>/dev/null | sort -h | tail -15"; done < "$TMPD/fs"
  VACT=()
  # orden: por severidad y, dentro de ella, el orden en que se agregan (primero lo que detiene el dano, luego la causa de fondo)
  for s in 3 2 1 0; do for i in "${!ACT_S[@]}"; do [ "${ACT_S[$i]}" = "$s" ] && VACT+=("${ACT_S[$i]}|${ACT_T[$i]}|${ACT_O[$i]}|${ACT_E[$i]}|${ACT_C[$i]}"); done; done

  for s in 3 2 1 0; do for i in "${!CAUSE_S[@]}"; do [ "${CAUSE_S[$i]}" = "$s" ] && cause+=("${CAUSE_T[$i]}"); done; done
  for s in "${F_SEV[@]}"; do [ "$s" -gt "$overall" ] && overall=$s; done
  VCAUSE=("${cause[@]}"); VOVERALL=$overall; VSHARE=$share

  # ---------------- titular del panel: causa principal + las siguientes (una frase cada una) ----------------
  PANEL_ALSO=()
  if [ "${#cause[@]}" -gt 0 ]; then
    PANEL_HEAD=$(first_sentence "${cause[0]}")
    i=0; for c in "${cause[@]}"; do i=$((i + 1)); [ $i = 1 ] && continue; [ $i -gt 3 ] && break; PANEL_ALSO+=("$(first_sentence "$c")"); done
    [ "${#cause[@]}" -gt 3 ] && PANEL_ALSO+=("y $((${#cause[@]} - 3)) causa(s) mas en el detalle (-d)")
  else
    PANEL_HEAD="Sin saturacion en este momento: servidor y BD dentro de rangos normales."
    i=0; for c in "${F_SEV[@]}"; do [ "$c" -ge 2 ] && i=$((i + 1)); done
    [ "$i" -gt 0 ] && PANEL_ALSO+=("Hay $i punto(s) de atencion que no explican un consumo alto hoy, pero conviene revisar (HALLAZGOS en el detalle, -d)")
    [ "$i" = 0 ] && PANEL_ALSO+=("Si el usuario reporta lentitud: validar la hora exacta del problema (ASH/AWR historico), la aplicacion o la red")
  fi

  # ---------------- verificacion cruzada: el SO y la BD cuentan la misma historia? ----------------
  CONF_TXT=""
  if [ -n "$topi" ] && [ -n "$(dk "$topi" INSTANCE)" ]; then
    CONF_TXT=$(awk -v a="$(dk "$topi" V:OSCPU)" -v b="$(dk "$topi" V:DBCPU)" -v s="$topi" 'BEGIN{ a=a/100; b+=0; m=(a>b)?a:b; d=(a>b)?a-b:b-a
      if (m<0.5) printf "COINCIDEN: el SO y la BD %s reportan poco consumo de CPU (%.1f CPUs)", s, m
      else if (d<=m*0.3 || d<=0.5) printf "COINCIDEN: el SO mide %.1f CPUs en los procesos de la BD %s y la BD reporta %.1f. Diagnostico confiable", a, s, b
      else printf "NO COINCIDEN: el SO mide %.1f CPUs en los procesos de la BD %s y la BD reporta %.1f (carga variable o llamadas muy largas). Repetir con -i 30 antes de concluir", a, s, b }')
  fi
}

# "Cuando" de una accion a partir de su esfuerzo: AHORA (inmediato), PRONTO (bajo esfuerzo) o PLANIFICAR
when_txt() {
  case "$1" in
    inmediato)    printf '%sAHORA%s' "$cB" "$cN" ;;
    inmediato\ *) printf '%sAHORA%s %s' "$cB" "$cN" "${1#inmediato }" ;;
    bajo*)        printf '%sPRONTO%s, esfuerzo %s' "$cB" "$cN" "$1" ;;
    *)            printf '%sPLANIFICAR%s, esfuerzo %s' "$cB" "$cN" "$1" ;;
  esac
}

# Etiqueta legible de un dispositivo (montaje, LVM o diskgroup ASM)
dlabel() {
  local l
  l=$(awk -F'|' -v d="$1" '$1==d {print $2; exit}' "$TMPD/disk" 2>/dev/null)
  [ -z "$l" ] || [ "$l" = "-" ] && l=$(awk -F'|' -v d="$1" '$1==d {print $2; exit}' "$TMPD/asmmap" 2>/dev/null)
  [ -n "$l" ] && [ "$l" != "-" ] && printf ' (%s)' "$l"
}

# =============================================================================
#  PANEL: una pantalla, 5 preguntas, graficos de texto y acciones verificables
# =============================================================================
render_panel() {
  local sid x t p sv lat n i a b c d e lbl w col tot agg urg g l ch sbar leg ids id roles parts txt ori osrel
  local sep=" $G_SEP "
  osrel=$( (. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}") )
  t=""
  for sid in "${DB_SIDS[@]}"; do
    if [ -n "$(dk "$sid" INSTANCE)" ]; then t="$t${sep}BD $(dk "$sid" INSTANCE) ($(dk "$sid" VERSION), $(dk "$sid" ROLE))"
    else t="$t${sep}BD $sid (SIN DATOS)"; fi
  done
  [ "${#DB_SIDS[@]}" -eq 0 ] && t="${sep}solo sistema operativo"
  echo "$LINE"
  printf ' %sDIAG_CONSUMO v%s%s%s%s%s%s%s\n' "$cB" "$DIAG_VERSION" "$cN" "$sep" "$RUN_HOST" "$t" "$sep" "$(date '+%Y-%m-%d %H:%M')"
  printf ' %s CPUs%s%s GB RAM%s%s%smedido %s s (%s a %s)%s%sSOLO LECTURA: no se ejecuto nada%s\n' "$NCPU" "$sep" "$(div "${OS[MEM_TOTAL_MB]}" 1024 0)" "$sep" "$osrel" "$sep" \
    "$INTERVAL" "$T_START" "$T_END" "$sep" "$cC" "$cN"
  echo "$LINE"

  # ---------- titular
  case "$VOVERALL" in 3) w="CRITICO"; col=$cR ;; 2) w="ATENCION"; col=$cY ;; *) w="NORMAL"; col=$cG ;; esac
  echo
  wrapp "  ${col}${G_DOT} $(printf '%-8s' "$w")${cN}  " "              " "${cB}${PANEL_HEAD}${cN}"
  for x in "${PANEL_ALSO[@]}"; do wrapp "              + " "                " "$x"; done
  [ -n "$CONF_TXT" ] && wrapp "              ${cC}Verificacion cruzada SO/BD: " "                " "${CONF_TXT}.${cN}"

  # ---------- 1. esta saturado?
  ptitle "1. ESTA SATURADO?" "(cada barra = capacidad usada de ese recurso)"
  t="$(awk -v b="${OS[CPU_BUSY]}" -v n="$NCPU" 'BEGIN{printf "%.1f", b*n/100}') de $NCPU CPUs${sep}cola ${OS[RUNQ_RATIO]} por CPU"
  [ "${OS[SEV_STEAL]}" -ge 2 ] && t="$t${sep}steal ${OS[CPU_STEAL]}%"
  [ "${OS[SEV_IOW]}" -ge 2 ] && t="$t${sep}iowait ${OS[CPU_IOW]}%"
  prow "CPU del servidor" "${OS[CPU_BUSY]}" "${OS[SEV_CPU]}" "$(printf '%.0f' "${OS[CPU_BUSY]}")%" "$t"
  p=$(awk -v a="${OS[MEM_AVAIL_EFF_PCT]}" 'BEGIN{v=100-a; if (v<0) v=0; printf "%.0f", v}')
  t="$(div "${OS[MEM_AVAIL_MB]}" 1024 1) GB disponibles${sep}"
  if [ "${OS[PAGING]}" = 1 ]; then t="${t}PAGINANDO (swap ${OS[SWAP_RATE]} pag/s)"; else t="${t}sin paginado"; fi
  [ "${OS[OOM_D]:-0}" -gt 0 ] 2>/dev/null && t="$t${sep}OOM killer activo"
  prow "Memoria" "$p" "${OS[SEV_MEM]}" "$p%" "$t"
  lat=${OS[DISK_MAX_AWAIT]}; x=""
  for sid in "${DB_SIDS[@]}"; do a=$(dk "$sid" V:LAT_READ); [ -n "$a" ] && { lat=$a; x="${sep}latencia vista por la BD"; break; }; done
  sv=$(maxsev "${OS[SEV_IO]}" "$(sev_hi "$lat" $AWAIT_WARN $AWAIT_CRIT)")
  prow "Disco (latencia)" "$(awk -v l="$lat" -v c="$AWAIT_CRIT" 'BEGIN{printf "%.0f", l*100/c}')" "$sv" "$lat ms" "${OS[DISK_IOPS]} IOPS${sep}${OS[DISK_MBS]} MB/s$x"
  for sid in "${DB_SIDS[@]}"; do
    if [ -z "$(dk "$sid" INSTANCE)" ]; then printf '  %-19.19s %s(sin datos: la BD no respondio o no se pudo conectar)%s\n' "BD $sid" "$cR" "$cN"; continue; fi
    p=$(awk -v r="$(dk "$sid" V:RATIO)" 'BEGIN{printf "%.0f", r*100}')
    prow "Carga BD $sid" "$p" "$(dk "$sid" V:SEV_AAS)" "$p%" "$(dk "$sid" V:AAS) sesiones activas para $(dk "$sid" V:CPUC) CPUs"
    if [ -n "$(dk "$sid" V:PROC_PCT)" ]; then
      t="$(dk "$sid" V:PROC_CUR) de $(dk "$sid" V:PROC_LIM) procesos${sep}$(dk "$sid" SES_ACTIVE) trabajando, $(dk "$sid" V:INA_N) inactivas"
      [ -n "$(dk "$sid" V:ORA20)" ] && t="$t${sep}ORA-00020 x$(dk "$sid" V:ORA20)"
      prow "Conexiones $sid" "$(dk "$sid" V:PROC_PCT)" "$(dk "$sid" V:PROC_SEV)" "$(dk "$sid" V:PROC_PCT)%" "$t"
    fi
  done
  IFS='|' read -r a b < <({ awk -F'|' '{print "filesystem " $1 "|" $5}' "$TMPD/fs"
      for sid in "${DB_SIDS[@]}"; do
        [ -n "$(dk "$sid" V:FRA)" ] && echo "FRA de $sid|$(dk "$sid" V:FRA)"
        [ -n "$(dk "$sid" V:TEMP_PCT)" ] && echo "TEMP de $sid|$(dk "$sid" V:TEMP_PCT)"
        [ -n "$(dk "$sid" V:ASM_MAX)" ] && echo "ASM ${DKV[$sid|V:ASM_MAX]% *}|${DKV[$sid|V:ASM_MAX]##* }"
      done; } | sort -t'|' -k2,2nr | head -1)
  [ -n "$a" ] && prow "Espacio" "${b:-0}" "$(sev_hi "${b:-0}" $FS_WARN $FS_CRIT)" "${b:-0}%" "el mas lleno: $a"
  if [ "${OS[PSI]}" = 1 ]; then
    pcol() { if fge "$1" "$2"; then printf '%s' "$cY"; else printf '%s' "$cG"; fi; }
    printf '  %-19s CPU %s%s%%%s%smemoria %s%s%%%s%sI/O %s%s%%%s   %s= %% del tiempo con procesos FRENADOS esperando ese recurso%s\n' "Presion (PSI)" \
      "$(pcol "${OS[PSI_CPU_SOME]:-0}" "$PSI_CPU_WARN")" "${OS[PSI_CPU_SOME]:-0}" "$cN" "$sep" \
      "$(pcol "${OS[PSI_MEMORY_SOME]:-0}" "$PSI_MEM_WARN")" "${OS[PSI_MEMORY_SOME]:-0}" "$cN" "$sep" \
      "$(pcol "${OS[PSI_IO_SOME]:-0}" "$PSI_IO_WARN")" "${OS[PSI_IO_SOME]:-0}" "$cN" "$cC" "$cN"
  fi
  if [ -s "$TMPD/cpusec" ]; then
    read -r a b < <(awk '{ if (NR==1 || $1<mn) mn=$1; if ($1>mx) mx=$1 } END{print mn+0, mx+0}' "$TMPD/cpusec")
    printf '  %-19s %s  CPU segundo a segundo (min %s%%, max %s%%; altura total = 100%%)\n' "Tendencia" "$(spark "$(tr '\n' ' ' < "$TMPD/cpusec")" 100 40)" "$a" "$b"
  fi
  for sid in "${DB_SIDS[@]}"; do
    x=$(grep '^@@ASHTL|' "$TMPD/db_$sid.dat" 2>/dev/null | awk -F'|' '{ s=$3+0; if (s<=0) s=60; printf "%.2f ", $4/s }')
    [ -z "$x" ] && continue
    case "$(dk "$sid" V:SINCE)" in
      SINCE\|DESDE\|*)   IFS='|' read -r _ _ a b _ <<< "$(dk "$sid" V:SINCE)"; t="${cY}carga alta desde las $a y sigue ($b min seguidos)${cN}" ;;
      SINCE\|PICO\|*)    IFS='|' read -r _ _ a b c <<< "$(dk "$sid" V:SINCE)"; t="hubo un pico a las $a (AAS $b); ahora $c" ;;
      SINCE\|ESTABLE\|*) t="carga estable: no es un evento nuevo" ;;
      *) t="" ;;
    esac
    printf '  %-19.19s %s  carga por minuto, %s min (altura total = %s CPUs)%s\n' "Historia BD $sid" "$(spark "$x" "$(dk "$sid" V:CPUC)" 40)" "$ASH_MIN" "$(dk "$sid" V:CPUC)" "${t:+${sep}$t}"
  done

  # ---------- 2. quien consume?
  ptitle "2. QUIEN CONSUME LA CPU?" "(reparto de la CPU usada, por dueno de los procesos)"
  if [ -s "$TMPD/catcpu" ] && fge "${OS[PROC_CPU]}" 2; then
    head -4 "$TMPD/catcpu" | awk -F'|' -v t="${OS[PROC_CPU]}" '{ p=(t>0) ? $2*100/t : 0; if (NR==1 || p>=3) printf "%s|%.0f|%.1f\n", $1, p, $2/100 }' > "$TMPD/pwho"
    while IFS='|' read -r lbl p c; do
      printf '  %-42.42s %s %s%4s%%%s  %s CPUs\n' "$lbl" "$(gbar "$p" 26 1)" "$cB" "$p" "$cN" "$c"
    done < "$TMPD/pwho"
    if [ "${#DB_SIDS[@]}" -gt 0 ]; then
      if [ "${OS[SEV_CPU]}" -lt 2 ]; then x="la CPU no esta saturada"
      elif fge "$VSHARE" 60; then x="el problema esta DENTRO de la BD: seguir con 3 y 4"
      elif fge "$VSHARE" 30; then x="la BD explica solo una parte: hay consumo relevante FUERA de la BD"
      else x="el consumo principal NO es de la BD: escalar al dueno del primer proceso"; fi
      printf '  %s Las bases de datos usan el %s%s%%%s de la CPU consumida: %s.\n' "$G_ARR" "$cB" "$VSHARE" "$cN" "$x"
    fi
    if [ "${#DB_SIDS[@]}" -eq 0 ] || ! fge "$VSHARE" 60; then
      sort -t'|' -k6,6nr "$TMPD/procs" | awk -F'|' '$6>=5' | head -3 | awk -F'|' "$AWKLIB"'{ printf "     PID %-8s %-9.9s %5.0f%% de una CPU   %s\n", $1, $2, $6, cut($15,70) }'
    fi
  else
    echo "  CPU casi sin uso durante la medicion: ningun proceso destaca."
  fi

  # ---------- 3 y 4. por cada BD: en que se va el tiempo y que SQL / aplicacion
  for sid in "${DB_SIDS[@]}"; do
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    agg="$TMPD/agg_$sid"; tot=$(awk -F'|' '$1=="TOT"{print $2}' "$agg" 2>/dev/null); [ -z "$tot" ] && tot=0
    ptitle "3. EN QUE SE VA EL TIEMPO DE LA BD $sid?" "(de cada 100 sesiones activas, cuantas estaban en cada cosa)"
    if [ "$tot" -eq 0 ]; then
      echo "  BD tranquila: no hubo sesiones trabajando ni esperando (no ociosas) durante la medicion."
    else
      awk -F'|' -v t="$tot" '$1=="CLS" { g=$2
          if (g=="User I/O" || g=="System I/O") g="I/O"; else if (g=="Concurrency") g="Concurrencia"; else if (g=="Application") g="Bloqueos"
          else if (g=="Cluster") g="RAC"; else if (g!="CPU" && g!="Commit") g="Otros"
          a[g]+=$3 }
        END { for (g in a) printf "%s|%.0f\n", g, a[g]*100/t }' "$agg" | sort -t'|' -k2,2nr > "$TMPD/pcls_$sid"
      sbar=""; leg=""
      while IFS='|' read -r g p; do
        case "$g" in CPU) col=$cG; l=C ;; I/O) col=$cU; l=I ;; Concurrencia) col=$cM; l=X ;; Bloqueos) col=$cR; l=L ;; RAC) col=$cC; l=G ;; Commit) col=$cY; l=K ;; *) col=""; l=O ;; esac
        if [ -n "$cN" ]; then ch=$G_FULL; else ch=$l; fi
        sbar="$sbar$col$(rep "$ch" $(( (p * 60 + 50) / 100 )))$cN"
        [ "$p" -ge 1 ] && leg="$leg$col$ch$cN $g $p%   "
      done < "$TMPD/pcls_$sid"
      printf '  %s\n  %s\n' "$sbar" "$leg"
      x=$(dk "$sid" V:EV1)
      [ -n "$x" ] && wrapp "  Evento principal: ${cB}$x${cN} ($(dk "$sid" V:EV1_PCT)%) $G_ARR " "     " "$(explain_event "$x")"
      x=$(dk "$sid" V:EV2)
      [ -n "$x" ] && fge "$(dk "$sid" V:EV2_PCT)" 15 && wrapp "  Segundo evento:   ${cB}$x${cN} ($(dk "$sid" V:EV2_PCT)%) $G_ARR " "     " "$(explain_event "$x")"
    fi

    ptitle "4. QUE SQL / APLICACION EN $sid?" "(los SQL que explican la carga y quien los envia)"
    ids=$(printf '%s\n%s\n%s\n' "$(dk "$sid" V:TOPSQL)" "$(dk "$sid" V:CPUSQL)" "$(fge "$(dk "$sid" V:IOSQL_FIS)" 500 && dk "$sid" V:IOSQL)" | awk 'NF && !s[$0]++' | head -3)
    i=0
    for id in $ids; do
      i=$((i + 1)); roles=""; parts=""
      if [ "$id" = "$(dk "$sid" V:TOPSQL)" ]; then
        roles="ACTIVIDAD"; parts="$(dk "$sid" V:TOPSQL_PCT)% de la actividad ($(dk "$sid" V:TOPSQL_SES) sesiones, '$(dk "$sid" V:TOPSQL_EV)')"
      fi
      if [ "$id" = "$(dk "$sid" V:CPUSQL)" ]; then
        roles="${roles:+$roles + }CPU"
        parts="${parts:+$parts$sep}$(div "$(dk "$sid" V:CPUSQL_CPUS)" 1 1) CPUs${sep}$(hnum "$(dk "$sid" V:CPUSQL_EXS)") ejec/s${sep}$(hnum "$(dk "$sid" V:CPUSQL_GETS)") bloques de memoria por ejec"
      fi
      if [ "$id" = "$(dk "$sid" V:IOSQL)" ] && fge "$(dk "$sid" V:IOSQL_FIS)" 50; then
        roles="${roles:+$roles + }DISCO"
        parts="${parts:+$parts$sep}lee de disco $(hnum "$(dk "$sid" V:IOSQL_FIS)") bloques/s ($(dk "$sid" V:IOSQL_GBMIN) GB/min)"
      fi
      ori=$(sql_origin "$sid" "$id")
      printf '  %s#%s %s%s  el de mas %s%s\n' "$cB" "$i" "$id" "$cN" "${roles:-actividad}" "${ori:+${sep}aplicacion: ${cB}$ori${cN}}"
      [ -n "$parts" ] && printf '     %s\n' "$parts"
      txt=$(sqltxt "$sid" "$id"); [ -n "$txt" ] && printf '     %s%.100s%s\n' "$cC" "$txt" "$cN"
      x=$(printf '%s' "$(dk "$sid" V:ASH_PHV)" | grep -o "$id ([0-9]* planes)" | head -1); x=${x#* (}; x=${x%)}
      [ -n "$x" ] && printf '     %s! Uso %s en los ultimos %s min: posible CAMBIO DE PLAN.%s\n' "$cY" "$x" "$ASH_MIN" "$cN"
      if [ "$id" = "$(dk "$sid" V:CPUSQL)" ] && [ -n "$(dk "$sid" V:CPUSQL_HINT)" ]; then wrapp "     ${cY}! Pista: " "       " "$(dk "$sid" V:CPUSQL_HINT)${cN}"
      elif [ "$id" = "$(dk "$sid" V:IOSQL)" ] && [ -n "$(dk "$sid" V:IOSQL_HINT)" ]; then wrapp "     ${cY}! Pista: " "       " "$(dk "$sid" V:IOSQL_HINT)${cN}"; fi
    done
    [ "$i" = 0 ] && echo "  Sin SQL relevante durante la medicion."
    [ -n "$(dk "$sid" V:ORI_TXT)" ] && printf '  Aplicaciones (%% de la carga): %s\n' "$(dk "$sid" V:ORI_TXT)"
    [ -n "$(dk "$sid" V:BLK)" ] && wrapp "  ${cR}BLOQUEO:${cN} " "     " "$(dk "$sid" V:BLK)."
    [ "${DKV[$sid|V:LONG_N]:-0}" -gt 0 ] && wrapp "  Querys largas: " "     " "$(dk "$sid" V:LONG_N) con mas de $LONG_MIN min. La mas larga: $(dk "$sid" V:LONG1)."
    [ "${DKV[$sid|V:ALERT_SEV]:-0}" -ge 2 ] && printf '  %sAlert log (60 min): %s%s\n' "$cY" "$(dk "$sid" V:ALERT_TXT)" "$cN"
  done

  # ---------- 5. que hacer?
  ptitle "5. QUE HACER?" "(en este orden; NADA de esto se ejecuto: verificar antes de actuar)"
  if [ "${#VACT[@]}" -eq 0 ]; then
    echo "  Sin acciones necesarias ahora. Si el sintoma reaparece: ./diag_consumo.sh -i 30"
  else
    i=0
    for x in "${VACT[@]}"; do
      i=$((i + 1)); [ $i -gt "$PANEL_MAX_ACT" ] && break
      IFS='|' read -r a b c d e <<< "$x"
      wrapp "  $i. $(sevtag "$a") ${cB}" "     " "$b${cN}"
      printf '     Cuando: %s%s%sResponsable: %s\n' "$(when_txt "$d")" "$cN" "$sep" "$c"
      [ -n "$e" ] && printf '     %sVerificar: %s%s\n' "$cC" "$e" "$cN"
    done
    [ "${#VACT[@]}" -gt "$PANEL_MAX_ACT" ] && printf '  (+%s acciones mas en el PLAN DE ACCION del detalle)\n' "$(( ${#VACT[@]} - PANEL_MAX_ACT ))"
  fi
  echo "$LINE"
}

# =============================================================================
#  VEREDICTO DEL DETALLE: conclusion completa, plan, siguientes pasos y hallazgos
# =============================================================================
render_verdict() {
  local s i c a b sn w e sid sql urg
  local -a cause=("${VCAUSE[@]}")
  section "VEREDICTO  -  CONCLUSION COMPLETA, PLAN DE ACCION Y HALLAZGOS" "$VOVERALL"

  subsec "CONCLUSION (para explicar en la sesion)"
  if [ "${#cause[@]}" -eq 0 ]; then
    if [ "$VOVERALL" -le 1 ]; then
      echo "   No hay un cuello de botella evidente en este momento: servidor y BD dentro de rangos normales."
      echo "   Si el usuario reporta lentitud: validar el periodo exacto (ASH/AWR historico), la aplicacion o la red."
    else
      echo "   No hay saturacion. Puntos de atencion (no explican un consumo alto hoy, pero conviene revisarlos):"
      i=0; for c in "${!F_SEV[@]}"; do [ "${F_SEV[$c]}" -ge 2 ] && { i=$((i + 1)); [ $i -le 5 ] && wrapp "   - " "     " "${F_TXT[$c]}"; }; done
    fi
  else
    i=0; for c in "${cause[@]}"; do i=$((i + 1)); [ $i -gt 6 ] && break; wrapp "   ${cB}$i. " "      " "$c${cN}"; done
  fi
  [ -n "$CONF_TXT" ] && wrapp "   ${cC}Verificacion cruzada SO/BD: " "      " "${CONF_TXT}.${cN}"

  subsec "PLAN DE ACCION  (que hacer, cuando, quien y como verificar; NADA de esto se ejecuto)"
  if [ "${#VACT[@]}" -eq 0 ]; then
    echo "   Sin acciones necesarias en este momento."
  else
    i=0
    for c in "${VACT[@]}"; do
      i=$((i + 1)); [ $i -gt 12 ] && break
      IFS='|' read -r a b sn w e <<< "$c"
      wrapp "   $(printf '%2d' "$i"). $(sevtag "$a") " "                  " "$b"
      printf '                  -> Cuando: %s%s  |  Responsable: %s\n' "$(when_txt "$w")" "$cN" "$sn"
      [ -n "$e" ] && printf '                  -> Verificar: %s\n' "$e"
    done
  fi

  # ---------------- siguientes pasos ----------------
  for sid in "${DB_SIDS[@]}"; do
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    for sql in $(printf '%s\n%s\n%s\n' "$(dk "$sid" V:CPUSQL)" "$(dk "$sid" V:TOPSQL)" "$(dk "$sid" V:IOSQL)" | awk 'NF && !s[$0]++' | head -2); do
      add_next "Plan del SQL $sql en $sid: SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('$sql',NULL,'TYPICAL +PEEKED_BINDS'));"
      add_next "Costo por ejecucion de $sql (version con alias claros en el archivo de pasos): SELECT child_number \"Version cursor\", plan_hash_value \"Plan (id)\", executions \"Veces ejecutado\", ROUND(elapsed_time/1e6/NULLIF(executions,0),2) \"Seg por ejecucion\", ROUND(buffer_gets/NULLIF(executions,0)) \"Bloques memoria x ejec\", ROUND(disk_reads/NULLIF(executions,0)) \"Bloques disco x ejec\", TO_CHAR(last_active_time,'YYYY-MM-DD HH24:MI:SS') \"Ultima vez usado\" FROM v\$sql WHERE sql_id='$sql';"
    done
    fge "$(dk "$sid" V:LOGONS)" $LOGON_WARN && add_next "Conexiones por origen en $sid: SELECT machine, program, COUNT(*) total, SUM(DECODE(status,'ACTIVE',1,0)) activas, MIN(logon_time) primera FROM v\$session WHERE type='USER' GROUP BY machine, program ORDER BY 3 DESC;"
    fge "$(dk "$sid" V:HPARSE)" $HPARSE_WARN && add_next "SQL sin binds en $sid: SELECT * FROM (SELECT force_matching_signature, COUNT(*) n, MAX(sql_id) ejemplo FROM v\$sqlarea GROUP BY force_matching_signature HAVING COUNT(*) > 50 ORDER BY 2 DESC) WHERE ROWNUM <= 10;"
    if [ "$(dk "$sid" ASH_USED)" = 1 ]; then
      [ -n "$(dk "$sid" V:TOPSQL)" ] && add_next "Historia del plan (Diagnostics Pack): SELECT snap_id, plan_hash_value, executions_delta, ROUND(elapsed_time_delta/1e3/NULLIF(executions_delta,0)) ms_x_ejec FROM dba_hist_sqlstat WHERE sql_id='$(dk "$sid" V:TOPSQL)' ORDER BY snap_id;"
      add_next "Reporte ASH del periodo del problema en $sid: @?/rdbms/admin/ashrpt.sql"
    fi
    case "$(dk "$sid" P:control_management_pack_access)" in
      *TUNING*) [ -n "$(dk "$sid" V:TOPSQL)" ] && add_next "SQL Monitor (Tuning Pack): SELECT DBMS_SQLTUNE.REPORT_SQL_MONITOR(sql_id=>'$(dk "$sid" V:TOPSQL)', type=>'TEXT') FROM dual;" ;;
    esac
  done
  subsec "SIGUIENTES PASOS DE DIAGNOSTICO  (referencia: NADA de esto se ejecuto)"
  if [ "${#NEXT_STEPS[@]}" -eq 0 ]; then
    echo "   Sin pasos adicionales: repetir el diagnostico si el sintoma reaparece (./diag_consumo.sh -i 30)."
  else
    i=0; for c in "${NEXT_STEPS[@]}"; do i=$((i + 1)); [ $i -gt 9 ] && break; wrapp "   $i. " "      " "$c"; done
  fi
  for sid in "${DB_SIDS[@]}"; do
    [ -n "$(dk "$sid" V:PASOS)" ] && printf '   %sConsultas formateadas (alias claros, planes, sesiones, inactivas y KILL de referencia) para %s:%s\n      sqlplus / as sysdba @%s\n' "$cB" "$sid" "$cN" "$(dk "$sid" V:PASOS)"
  done

  subsec "TODOS LOS HALLAZGOS (de mayor a menor severidad)"
  if [ "${#F_SEV[@]}" -eq 0 ]; then
    printf '   %s Sin hallazgos.\n' "$(sevtag 0)"
  else
    for s in 3 2 1; do
      for i in "${!F_SEV[@]}"; do [ "${F_SEV[$i]}" = "$s" ] && wrapp "   $(sevtag "$s")  " "               " "${F_TXT[$i]}"; done
    done
  fi
}

# Archivo .sql de PASOS para el DBA: solo SELECT, con encabezados en lenguaje claro.
# Los KILL SESSION aparecen como TEXTO generado (referencia); nunca se ejecutan.
# Reglas SQL*Plus que se respetan aqui:
#  - ninguna linea de comando SQL*Plus (PROMPT, COLUMN, SET) termina en '-': el guion final es
#    "continuacion" y se come la linea siguiente (SP2-0734).
#  - tablas anchas con encabezados de 2 lineas (COLUMN ... HEADING 'a|b') para caber en ~160 columnas.
gen_pasos() {
  local sid=$1 f ids id lic t
  f=$(dk "$sid" V:PASOS); [ -z "$f" ] && return 0
  ids=$(printf '%s\n%s\n%s\n' "$(dk "$sid" V:CPUSQL)" "$(dk "$sid" V:IOSQL)" "$(dk "$sid" V:TOPSQL)" | awk 'NF && !s[$0]++' | head -3)
  lic=$(dk "$sid" P:control_management_pack_access)
  t="$TMPD/pasos_$sid.tmp"
  {
    cat <<'EOF_H' | sed -e "s|__HOST__|$(hostname -s 2>/dev/null)|" -e "s|__SID__|$sid|" -e "s|__TS__|$(date '+%Y-%m-%d %H:%M:%S')|" -e "s|__FILE__|$f|" -e "s|__VER__|$DIAG_VERSION|"
-- =============================================================================
--  PASOS DE DIAGNOSTICO generados por diag_consumo.sh v__VER__
--  Servidor __HOST__  |  BD __SID__  |  generado __TS__
--  ESTE ARCHIVO SOLO CONTIENE CONSULTAS (SELECT): no modifica la BD.
--  Los comandos KILL SESSION aparecen como TEXTO producido por un SELECT:
--  son de REFERENCIA (soluciones que el cliente puede pedir) y solo se usan
--  copiandolos a mano, revisados y CON AUTORIZACION DEL CLIENTE.
--  Uso (acentos correctos y salida a archivo para revisarla con calma):
--    export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
--    sqlplus / as sysdba @__FILE__
--  La salida queda tambien en __FILE__.log
-- =============================================================================
SET LINESIZE 200 PAGESIZE 50000 TRIMOUT ON TRIMSPOOL ON TAB OFF VERIFY OFF DEFINE OFF FEEDBACK ON WRAP ON
SPOOL __FILE__.log
COLUMN usuario        HEADING 'Usuario'                 FORMAT A21 TRUNCATED
COLUMN aplicacion     HEADING 'Aplicacion (origen)'     FORMAT A40 TRUNCATED
COLUMN maquina        HEADING 'Maquina (origen)'        FORMAT A28 TRUNCATED
COLUMN programa       HEADING 'Programa'                FORMAT A18 TRUNCATED
COLUMN estado         HEADING 'Estado'                  FORMAT A8
COLUMN inst           HEADING 'Inst'                    FORMAT 9999
COLUMN sid            HEADING 'SID'                     FORMAT 999999
COLUMN serial         HEADING 'Serial'                  FORMAT 999999
COLUMN pods           HEADING 'Pods'                    FORMAT 9999
COLUMN sesiones       HEADING 'Sesiones'                FORMAT 99999
COLUMN activas        HEADING 'Activas'                 FORMAT 99999
COLUMN inactivas      HEADING 'Inactivas'               FORMAT 99999
COLUMN killed         HEADING 'Marcadas|KILLED'         FORMAT 99999
COLUMN sin_sesion     HEADING 'Procesos|sin sesion'     FORMAT 99999
COLUMN x_pod          HEADING 'Por pod|(~pool)'         FORMAT 9990.9
COLUMN con_tx         HEADING 'Con|transac.'            FORMAT 99999
COLUMN nuevas_15m     HEADING 'Conect.|ult 15m'         FORMAT 99999
COLUMN i5             HEADING 'Inact|> 5 min'           FORMAT 99999
COLUMN i15            HEADING 'Inact|> 15 min'          FORMAT 99999
COLUMN i30            HEADING 'Inact|> 30 min'          FORMAT 99999
COLUMN imax           HEADING 'Max min|inactiva'        FORMAT 99990
COLUMN c_select       HEADING 'SELECT'                  FORMAT 99999
COLUMN c_insert       HEADING 'INSERT'                  FORMAT 99999
COLUMN c_update       HEADING 'UPDATE'                  FORMAT 99999
COLUMN c_delete       HEADING 'DELETE'                  FORMAT 99999
COLUMN c_merge        HEADING 'MERGE'                   FORMAT 99999
COLUMN c_plsql        HEADING 'PL/SQL'                  FORMAT 99999
COLUMN c_otra         HEADING 'Otra'                    FORMAT 99999
COLUMN pga_mb         HEADING 'PGA|MB'                  FORMAT 999990
COLUMN mas_antigua    HEADING 'Conexion|mas antigua'    FORMAT A11
COLUMN mas_reciente   HEADING 'Conexion|mas reciente'   FORMAT A12
COLUMN a5             HEADING 'Conect.|< 5 min'         FORMAT 99999
COLUMN a15            HEADING '5 a 15|min'              FORMAT 99999
COLUMN a30            HEADING '15 a 30|min'             FORMAT 99999
COLUMN a60            HEADING '30 a 60|min'             FORMAT 99999
COLUMN a60m           HEADING 'Mas de|1 hora'           FORMAT 99999
COLUMN minuto         HEADING 'Minuto'                  FORMAT A6
COLUMN nuevas         HEADING 'Conexiones|nuevas'       FORMAT 99999
COLUMN ult_sent       HEADING 'Ultima|sentencia'        FORMAT A9
COLUMN min_sin_act    HEADING 'Min sin|actividad'       FORMAT 99990
COLUMN conectada      HEADING 'Conectada|(dia hora)'    FORMAT A8
COLUMN tx             HEADING 'TX|abierta'              FORMAT A7
COLUMN min_tx         HEADING 'Min con|TX'              FORMAT 99990
COLUMN undo_blq       HEADING 'Bloques|undo'            FORMAT 9999990
COLUMN bloquea_a      HEADING 'Bloquea|a'               FORMAT 9990
COLUMN sql_id         HEADING 'SQL (actual|o ultimo)'   FORMAT A13
COLUMN liberables     HEADING 'Procesos que|se liberarian' FORMAT 999999
COLUMN comando        HEADING 'Comando (revisar antes; NO ejecutado)' FORMAT A72
COLUMN version_cursor HEADING 'Version|cursor'          FORMAT 99999
COLUMN plan_id        HEADING 'Plan|(id)'               FORMAT 9999999999
COLUMN veces_ejec     HEADING 'Veces|ejecutado'         FORMAT 999,999,990
COLUMN seg_x_ejec     HEADING 'Seg por|ejecucion'       FORMAT 99,990.99
COLUMN seg_cpu_x_ejec HEADING 'Seg CPU|x ejecucion'     FORMAT 99,990.99
COLUMN blq_mem_x_ejec HEADING 'Bloques memoria|x ejecucion' FORMAT 999,999,990
COLUMN blq_dis_x_ejec HEADING 'Bloques disco|x ejecucion'   FORMAT 999,999,990
COLUMN filas_x_ejec   HEADING 'Filas|x ejec'            FORMAT 99,999,990
COLUMN min_totales    HEADING 'Minutos|totales'         FORMAT 9,999,990.9
COLUMN ultima_vez     HEADING 'Ultima vez|usado'        FORMAT A19
COLUMN inicio         HEADING 'Inicio de la|ejecucion'  FORMAT A19
COLUMN min_corriendo  HEADING 'Minutos|corriendo'       FORMAT 99990.9
COLUMN blq_dis_ses    HEADING 'Bloques disco|(sesion)'  FORMAT 999,999,999,990
COLUMN blq_mem_ses    HEADING 'Bloques memoria|(sesion)' FORMAT 999,999,999,990
COLUMN esperando      HEADING 'Esperando'               FORMAT A30 TRUNCATED
COLUMN operacion      HEADING 'Operacion'               FORMAT A28 TRUNCATED
COLUMN avance         HEADING 'Avance|%'                FORMAT 990.9
COLUMN min_faltan     HEADING 'Minutos|que faltan'      FORMAT 99990.9
COLUMN hora           HEADING 'Hora'                    FORMAT A16
COLUMN parametro      HEADING 'Parametro'               FORMAT A25
COLUMN valor          HEADING 'Valor'                   FORMAT A20
COLUMN RESOURCE_NAME  FORMAT A20
EOF_H
    cat <<'EOF_P' | sed -e "s/__INACT__/$INACT_MIN/g"

PROMPT
PROMPT ===== 1. PROCESOS Y SESIONES: uso del limite (consulta del DBA) =====
SELECT (SELECT instance_name FROM v$instance) AS instance_name,
       resource_name,
       current_utilization,
       max_utilization,
       limit_value,
       ROUND((current_utilization / limit_value) * 100, 2) || ' %' AS uso_pct
  FROM v$resource_limit
 WHERE resource_name IN ('processes', 'sessions')
 ORDER BY resource_name;

PROMPT
PROMPT ===== 2. CONEXIONES POR APLICACION (pods agrupados por deployment; Por pod = tamano del pool) =====
SELECT s.username                                                                       AS usuario,
       REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')                         AS aplicacion,
       COUNT(DISTINCT s.machine)                                                        AS pods,
       COUNT(*)                                                                         AS sesiones,
       ROUND(COUNT(*)/COUNT(DISTINCT s.machine),1)                                      AS x_pod,
       SUM(DECODE(s.status,'ACTIVE',1,0))                                               AS activas,
       SUM(DECODE(s.status,'INACTIVE',1,0))                                             AS inactivas,
       SUM(CASE WHEN s.logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END)                AS nuevas_15m,
       ROUND(MAX(CASE WHEN s.status = 'INACTIVE' THEN s.last_call_et END)/60)           AS imax,
       TO_CHAR(MIN(s.logon_time),'MM-DD HH24:MI')                                       AS mas_antigua
  FROM gv$session s
 WHERE s.type = 'USER'
 GROUP BY s.username, REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')
 ORDER BY sesiones DESC;

PROMPT
PROMPT ===== 3. SESIONES POR USUARIO: estado y tipo de sentencia (COMMAND: actual si ACTIVE, ultima si INACTIVE) =====
SELECT s.username                                                                       AS usuario,
       COUNT(*)                                                                         AS sesiones,
       SUM(DECODE(s.status,'ACTIVE',1,0))                                               AS activas,
       SUM(DECODE(s.status,'INACTIVE',1,0))                                             AS inactivas,
       SUM(DECODE(s.status,'KILLED',1,0))                                               AS killed,
       SUM(CASE WHEN s.taddr IS NOT NULL THEN 1 ELSE 0 END)                             AS con_tx,
       SUM(CASE WHEN s.logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END)                AS nuevas_15m,
       SUM(DECODE(s.command,3,1,0))                                                     AS c_select,
       SUM(DECODE(s.command,2,1,0))                                                     AS c_insert,
       SUM(DECODE(s.command,6,1,0))                                                     AS c_update,
       SUM(DECODE(s.command,7,1,0))                                                     AS c_delete,
       SUM(DECODE(s.command,189,1,0))                                                   AS c_merge,
       SUM(CASE WHEN s.command IN (47,170) THEN 1 ELSE 0 END)                           AS c_plsql,
       SUM(CASE WHEN s.command IN (0,2,3,6,7,47,170,189) THEN 0 ELSE 1 END)             AS c_otra,
       ROUND(NVL(SUM(p.pga_alloc_mem),0)/1048576)                                       AS pga_mb
  FROM gv$session s
  LEFT JOIN gv$process p ON p.inst_id = s.inst_id AND p.addr = s.paddr
 WHERE s.type = 'USER'
 GROUP BY s.username
 ORDER BY sesiones DESC;

PROMPT
PROMPT ===== 4. CUANTO LLEVAN INACTIVAS (para elegir el umbral de cierre con el cliente; sin transaccion abierta) =====
SELECT NVL(s.username,'== TOTAL ==')                                                    AS usuario,
       COUNT(*)                                                                         AS inactivas,
       SUM(CASE WHEN s.last_call_et >= 300  THEN 1 ELSE 0 END)                          AS i5,
       SUM(CASE WHEN s.last_call_et >= 900  THEN 1 ELSE 0 END)                          AS i15,
       SUM(CASE WHEN s.last_call_et >= 1800 THEN 1 ELSE 0 END)                          AS i30,
       ROUND(MAX(s.last_call_et)/60)                                                    AS imax
  FROM gv$session s
 WHERE s.type = 'USER' AND s.status = 'INACTIVE' AND s.taddr IS NULL
 GROUP BY ROLLUP (s.username)
 ORDER BY GROUPING(s.username), inactivas DESC;

PROMPT
PROMPT ===== 5. EDAD DE LAS CONEXIONES (si casi todas son recientes, algo las cierra y el pool las reabre) =====
SELECT REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')                         AS aplicacion,
       COUNT(*)                                                                         AS sesiones,
       SUM(CASE WHEN s.logon_time >  SYSDATE - 5/1440 THEN 1 ELSE 0 END)                AS a5,
       SUM(CASE WHEN s.logon_time <= SYSDATE - 5/1440  AND s.logon_time > SYSDATE - 15/1440 THEN 1 ELSE 0 END) AS a15,
       SUM(CASE WHEN s.logon_time <= SYSDATE - 15/1440 AND s.logon_time > SYSDATE - 30/1440 THEN 1 ELSE 0 END) AS a30,
       SUM(CASE WHEN s.logon_time <= SYSDATE - 30/1440 AND s.logon_time > SYSDATE - 60/1440 THEN 1 ELSE 0 END) AS a60,
       SUM(CASE WHEN s.logon_time <= SYSDATE - 60/1440 THEN 1 ELSE 0 END)               AS a60m
  FROM gv$session s
 WHERE s.type = 'USER'
 GROUP BY REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')
 ORDER BY sesiones DESC;

PROMPT
PROMPT ===== 6. QUIEN ABRE CONEXIONES: por minuto, ultimos 30 min (solo las que siguen vivas) =====
SELECT TO_CHAR(TRUNC(s.logon_time,'MI'),'HH24:MI')                                      AS minuto,
       REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')                         AS aplicacion,
       COUNT(*)                                                                         AS nuevas
  FROM gv$session s
 WHERE s.type = 'USER' AND s.logon_time > SYSDATE - 30/1440
 GROUP BY TRUNC(s.logon_time,'MI'), REGEXP_REPLACE(s.machine,'-[a-z0-9]{6,10}-[a-z0-9]{5}$')
 ORDER BY 1, 3 DESC;

PROMPT
PROMPT ===== 7. DETALLE POR SESION para decidir con el cliente (inactivas primero, las mas antiguas arriba) =====
SELECT s.inst_id                                                                        AS inst,
       s.sid                                                                            AS sid,
       s.serial#                                                                        AS serial,
       s.username                                                                       AS usuario,
       s.status                                                                         AS estado,
       s.machine                                                                        AS maquina,
       DECODE(s.command,0,'-',2,'INSERT',3,'SELECT',6,'UPDATE',7,'DELETE',189,'MERGE',47,'PL/SQL',170,'CALL',
                        44,'COMMIT',45,'ROLLBACK',26,'LOCK','OTRA '||s.command)         AS ult_sent,
       ROUND(s.last_call_et/60)                                                         AS min_sin_act,
       TO_CHAR(s.logon_time,'DD HH24:MI')                                               AS conectada,
       CASE WHEN s.taddr IS NULL THEN 'no' ELSE 'SI' END                                AS tx,
       ROUND((SYSDATE - t.start_date)*1440)                                             AS min_tx,
       t.used_ublk                                                                      AS undo_blq,
       NVL(b.n,0)                                                                       AS bloquea_a,
       ROUND(p.pga_alloc_mem/1048576)                                                   AS pga_mb,
       NVL(s.sql_id, s.prev_sql_id)                                                     AS sql_id
  FROM gv$session s
  LEFT JOIN gv$process p     ON p.inst_id = s.inst_id AND p.addr = s.paddr
  LEFT JOIN gv$transaction t ON t.inst_id = s.inst_id AND t.addr = s.taddr
  LEFT JOIN (SELECT final_blocking_instance bi, final_blocking_session bs, COUNT(*) n
               FROM gv$session WHERE final_blocking_session_status = 'VALID'
              GROUP BY final_blocking_instance, final_blocking_session) b
         ON b.bi = s.inst_id AND b.bs = s.sid
 WHERE s.type = 'USER'
 ORDER BY DECODE(s.status,'INACTIVE',0,1), s.last_call_et DESC;

PROMPT
PROMPT ===== 8. PROCESOS QUE SE LIBERARIAN por usuario (INACTIVE > __INACT__ min, sin transaccion, sin bloquear) =====
SELECT NVL(s.username,'== TOTAL ==')                                                    AS usuario,
       COUNT(*)                                                                         AS liberables
  FROM gv$session s
 WHERE s.type = 'USER' AND s.status = 'INACTIVE' AND s.last_call_et >= __INACT__*60 AND s.taddr IS NULL
   AND NOT EXISTS (SELECT 1 FROM gv$session w WHERE w.final_blocking_instance = s.inst_id AND w.final_blocking_session = s.sid)
 GROUP BY ROLLUP (s.username)
 ORDER BY GROUPING(s.username), liberables DESC;

PROMPT
PROMPT ===== 9. REFERENCIA - NO EJECUTAR SIN AUTORIZACION DEL CLIENTE =====
PROMPT   Sesiones INACTIVE de mas de __INACT__ min, SIN transaccion abierta y que no bloquean a nadie (por usuario).
PROMPT   Antes: confirmar con el dueno de la aplicacion que su pool valida las conexiones
PROMPT   (si no, la aplicacion vera errores ORA-00028 / ORA-03113 al reutilizarlas).
PROMPT   Si sale vacio, ver la consulta 4 (cuanto llevan inactivas) y repetir el diagnostico con otro umbral de minutos.
SELECT s.username                                                                       AS usuario,
       s.machine                                                                        AS maquina,
       ROUND(s.last_call_et/60)                                                         AS min_sin_act,
       'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ',@' || s.inst_id || ''' IMMEDIATE;' AS comando
  FROM gv$session s
 WHERE s.type = 'USER' AND s.status = 'INACTIVE' AND s.last_call_et >= __INACT__*60
   AND s.taddr IS NULL AND s.username NOT IN ('SYS','SYSTEM')
   AND NOT EXISTS (SELECT 1 FROM gv$session w WHERE w.final_blocking_instance = s.inst_id AND w.final_blocking_session = s.sid)
 ORDER BY s.username, s.last_call_et DESC;

PROMPT
PROMPT ===== 10. Sesiones marcadas KILLED y procesos sin sesion (tambien ocupan cupos de PROCESSES) =====
SELECT inst_id AS inst, COUNT(*) AS killed FROM gv$session WHERE status = 'KILLED' GROUP BY inst_id;
SELECT p.inst_id AS inst, COUNT(*) AS sin_sesion
  FROM gv$process p
 WHERE p.background IS NULL AND p.spid IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM gv$session s WHERE s.inst_id = p.inst_id AND s.paddr = p.addr)
 GROUP BY p.inst_id;
EOF_P
    for id in $ids; do
      cat <<'EOF_S' | sed "s/__ID__/$id/g"

PROMPT
PROMPT ===== SQL __ID__: cuanto cuesta CADA ejecucion, por version del cursor =====
SELECT child_number                                       AS version_cursor,
       plan_hash_value                                    AS plan_id,
       executions                                         AS veces_ejec,
       ROUND(elapsed_time/1e6/NULLIF(executions,0),2)     AS seg_x_ejec,
       ROUND(cpu_time/1e6/NULLIF(executions,0),2)         AS seg_cpu_x_ejec,
       ROUND(buffer_gets/NULLIF(executions,0))            AS blq_mem_x_ejec,
       ROUND(disk_reads/NULLIF(executions,0))             AS blq_dis_x_ejec,
       ROUND(rows_processed/NULLIF(executions,0))         AS filas_x_ejec,
       ROUND(elapsed_time/6e7,1)                          AS min_totales,
       TO_CHAR(last_active_time,'YYYY-MM-DD HH24:MI:SS')  AS ultima_vez
  FROM v$sql
 WHERE sql_id = '__ID__'
 ORDER BY last_active_time DESC;

PROMPT
PROMPT >> Plan de ejecucion real de __ID__ (con los valores de las variables)
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('__ID__', NULL, 'TYPICAL +PEEKED_BINDS'));

PROMPT
PROMPT >> Sesiones ejecutando __ID__ AHORA: cuanto llevan y cuanto han leido
SELECT s.inst_id                                          AS inst,
       s.sid                                              AS sid,
       s.serial#                                          AS serial,
       s.username                                         AS usuario,
       s.machine                                          AS maquina,
       TO_CHAR(s.sql_exec_start,'YYYY-MM-DD HH24:MI:SS')  AS inicio,
       ROUND((SYSDATE - s.sql_exec_start)*1440,1)         AS min_corriendo,
       io.physical_reads                                  AS blq_dis_ses,
       io.consistent_gets + io.block_gets                 AS blq_mem_ses,
       DECODE(s.state,'WAITING',s.event,'ON CPU')         AS esperando
  FROM gv$session s, gv$sess_io io
 WHERE io.inst_id = s.inst_id AND io.sid = s.sid AND s.sql_id = '__ID__'
 ORDER BY s.sql_exec_start;
EOF_S
      case "$lic" in *DIAGNOSTIC*)
        cat <<'EOF_A' | sed "s/__ID__/$id/g"

PROMPT
PROMPT >> Historia de __ID__ por snapshot AWR (requiere Diagnostics Pack): hubo cambio de plan?
SELECT TO_CHAR(sn.begin_interval_time,'YYYY-MM-DD HH24:MI')                 AS hora,
       st.plan_hash_value                                                   AS plan_id,
       st.executions_delta                                                  AS veces_ejec,
       ROUND(st.elapsed_time_delta/1e6/NULLIF(st.executions_delta,0),2)     AS seg_x_ejec,
       ROUND(st.buffer_gets_delta/NULLIF(st.executions_delta,0))            AS blq_mem_x_ejec,
       ROUND(st.disk_reads_delta/NULLIF(st.executions_delta,0))             AS blq_dis_x_ejec
  FROM dba_hist_sqlstat st, dba_hist_snapshot sn
 WHERE st.snap_id = sn.snap_id AND st.dbid = sn.dbid AND st.instance_number = sn.instance_number
   AND st.sql_id = '__ID__' AND sn.begin_interval_time > SYSDATE - 7
 ORDER BY sn.begin_interval_time;
EOF_A
      ;; esac
    done
    cat <<'EOF_I' | sed -e "s/__LONG__/$LONG_MIN/g" -e "s/__HPN__/$(dk "$sid" V:HP_NEED)/g"

PROMPT
PROMPT ===== Querys que llevan mas de __LONG__ min: avance segun Oracle (V$SESSION_LONGOPS) =====
SELECT s.inst_id                                          AS inst,
       s.sid                                              AS sid,
       s.username                                         AS usuario,
       s.sql_id                                           AS sql_id,
       ROUND((SYSDATE - s.sql_exec_start)*1440,1)         AS min_corriendo,
       l.opname                                           AS operacion,
       ROUND(l.sofar/NULLIF(l.totalwork,0)*100,1)         AS avance,
       ROUND(l.time_remaining/60,1)                       AS min_faltan
  FROM gv$session s
  LEFT JOIN gv$session_longops l
    ON l.inst_id = s.inst_id AND l.sid = s.sid AND l.serial# = s.serial# AND l.sofar < l.totalwork
 WHERE s.type = 'USER' AND s.status = 'ACTIVE' AND s.sql_exec_start < SYSDATE - __LONG__/1440
 ORDER BY s.sql_exec_start;

PROMPT
PROMPT ===== Memoria de la instancia (para evaluar HugePages) =====
SELECT name AS parametro, display_value AS valor
  FROM v$parameter
 WHERE name IN ('sga_target','sga_max_size','memory_target','memory_max_target','pga_aggregate_target',
                'pga_aggregate_limit','use_large_pages','filesystemio_options','db_cache_size','processes');
-- HugePages: comandos de SOLO LECTURA en el sistema operativo (como root u oracle):
--   grep -i huge /proc/meminfo                         HugePages_Total / Free / Rsvd y Hugepagesize
--   grep PageTables /proc/meminfo                      memoria gastada en tablas de paginas
--   cat /sys/kernel/mm/transparent_hugepage/enabled    debe mostrar [never]            (MOS 1557478.1)
--   su - oracle -c 'ulimit -l'                         memlock: >= suma de las SGA     (MOS 361468.1)
--   ipcs -m                                            memoria compartida (SGA de cada instancia)
--   Calculo exacto con TODAS las instancias arriba: hugepages_settings.sh             (MOS 401749.1)
--   Estimado para la SGA de esta BD: vm.nr_hugepages ~ __HPN__ paginas de 2 MB
--   Con AMM (memory_target > 0) no se pueden usar                                      (MOS 749851.1)
--   Recomendado despues de configurarlas: use_large_pages=ONLY                          (MOS 1392497.1)
EOF_I
    if [ -n "$(dk "$sid" V:BLK_SID)" ]; then
      cat <<'EOF_B' | sed "s/__BLK__/$(dk "$sid" V:BLK_SID)/g"

PROMPT
PROMPT ===== Sesion que BLOQUEA a otras (inst:sid __BLK__) =====
SELECT inst_id AS inst, sid AS sid, serial# AS serial, username AS usuario, status AS estado,
       machine AS maquina, module AS programa, NVL(sql_id, prev_sql_id) AS sql_id,
       ROUND(last_call_et/60) AS min_sin_act,
       CASE WHEN taddr IS NOT NULL THEN 'SI' ELSE 'no' END AS tx
  FROM gv$session
 WHERE inst_id || ':' || sid = '__BLK__';
EOF_B
    fi
    printf '\nSPOOL OFF\n'
  } > "$t" 2>/dev/null
  # Proteccion: ningun comando SQL*Plus (PROMPT/COLUMN/SET/SPOOL) ni comentario puede terminar en '-'
  # (SQL*Plus lo toma como continuacion y se come la linea siguiente).
  sed -E -e '/^(PROMPT|COLUMN|SET|SPOOL|--)/ s/-+[[:space:]]*$/./' "$t" > "$f" 2>/dev/null && chmod 644 "$f" 2>/dev/null
  rm -f "$t"
  [ -s "$f" ] || DKV["$sid|V:PASOS"]=""
}

# Origen (aplicacion) de un SQL segun el muestreo o el cruce
sql_origin() {
  local o
  [ -z "$2" ] && return 0
  o=$(awk -F'|' -v id="$2" '$1=="SQL" && $2==id {print $6; exit}' "$TMPD/agg_$1" 2>/dev/null)
  [ -z "$o" ] || [ "$o" = "-" ] && o=$(awk -F'|' -v id="$2" "$AWKLIB"'$7==id {print norm($9); exit}' "$TMPD/xr_$1" 2>/dev/null)
  [ -z "$o" ] || [ "$o" = "-" ] && o=$(awk -F'|' -v id="$2" -v H="$(hostname -s 2>/dev/null)" "$AWKLIB"'$8==id {print norm($5); exit}' "$TMPD/long_$1" 2>/dev/null)
  [ "$o" = "-" ] && o=""
  printf '%s' "$o"
}

# =============================================================================
#  ORQUESTACION
# =============================================================================
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -s) ONLY_SID=$2; SID_SRC="-s"; shift 2 ;;
      -l) LONG_MIN=$2; shift 2 ;;
      --inactivas) INACT_MIN=$2; shift 2 ;;
      -d|--detalle) DETAIL=1; shift ;;
      -e|--ejecutivo) DETAIL=0; shift ;;      # compatibilidad con v1.x: el panel ya es la vista por defecto
      --ascii) DIAG_UTF=0; shift ;;
      --todas) ALL_DB=1; shift ;;
      -i) INTERVAL=$2; shift 2 ;;
      -m) ASH_MIN=$2; shift 2 ;;
      -n|--sin-ash) NO_ASH=1; shift ;;
      -q|--experto) QUIET=1; shift ;;
      -o) OUTDIR=$2; shift 2 ;;
      --no-guardar) SAVE=0; shift ;;
      --solo-so) SOLO_SO=1; shift ;;
      --glosario) setup_colors; glosario; exit 0 ;;
      -v|--version) echo "diag_consumo.sh v$DIAG_VERSION"; exit 0 ;;
      -h|--help|--ayuda) sed -n '2,/^#  Requiere/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
      *) echo "Opcion desconocida: $1  (use -h)"; exit 1 ;;
    esac
  done
  case "$INTERVAL" in ''|*[!0-9]*) echo "-i debe ser un entero"; exit 1 ;; esac
  case "$ASH_MIN" in ''|*[!0-9]*) echo "-m debe ser un entero"; exit 1 ;; esac
  case "$LONG_MIN$INACT_MIN" in *[!0-9]*) echo "-l y --inactivas deben ser enteros (minutos)"; exit 1 ;; esac
  [ -z "$LONG_MIN" ] || [ -z "$INACT_MIN" ] && { echo "-l y --inactivas requieren un valor (minutos)"; exit 1; }
  [ "$INTERVAL" -lt 3 ] && INTERVAL=3; [ "$INTERVAL" -gt 120 ] && INTERVAL=120
  [ "$ASH_MIN" -lt 1 ] && ASH_MIN=1; [ "$ASH_MIN" -gt 180 ] && ASH_MIN=180
  return 0
}

run_all() {
  local sid pids ash
  declare -A C1P C2P
  NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)
  if [ "$SOLO_SO" = 1 ]; then detect_instances; else db_prepare; fi

  progress "diag_consumo: midiendo SO y BD durante $INTERVAL s (solo lectura: no se ejecuta ninguna accion)..."
  for sid in "${DB_SIDS[@]}"; do
    gen_c1 > "$TMPD/c1_$sid.sql"
    run_sql "$sid" "${DB_OH[$sid]}" "${DB_OWNER[$sid]}" "$TMPD/c1_$sid.sql" "$TMPD/c1_$sid.out" $((INTERVAL + SQL_EXTRA)) &
    C1P[$sid]=$!
  done
  T_START=$(date +%H:%M:%S)
  os_measure
  T_END=$(date +%H:%M:%S)
  [ "${#DB_SIDS[@]}" -gt 0 ] && progress "diag_consumo: esperando las consultas de la BD..."
  for sid in "${DB_SIDS[@]}"; do
    wait "${C1P[$sid]}"; DB_RC1[$sid]=$?
  done
  MY_SPIDS=$(cat "$TMPD"/c1_*.out 2>/dev/null | awk -F'|' '/^@@KV\|MY_SPID\|/{printf "%s%s", (n++?",":""), $3}')
  os_analyze

  for sid in "${DB_SIDS[@]}"; do
    grep '^@@' "$TMPD/c1_$sid.out" > "$TMPD/db_$sid.dat" 2>/dev/null
    db_load "$sid"
    [ -z "$(dk "$sid" INSTANCE)" ] && continue
    pids=$(db_pidlist "$sid")
    ash=0
    if [ "$NO_ASH" = 0 ]; then case "$(dk "$sid" P:control_management_pack_access)" in *DIAGNOSTIC*) ash=1 ;; esac; fi
    DKV["$sid|ASH_USED"]=$ash
    gen_c2 "$pids" "$ash" > "$TMPD/c2_$sid.sql"
    run_sql "$sid" "${DB_OH[$sid]}" "${DB_OWNER[$sid]}" "$TMPD/c2_$sid.sql" "$TMPD/c2_$sid.out" 60 &
    C2P[$sid]=$!
  done
  for sid in "${!C2P[@]}"; do
    wait "${C2P[$sid]}"
    grep '^@@' "$TMPD/c2_$sid.out" >> "$TMPD/db_$sid.dat" 2>/dev/null
    db_load "$sid"
  done

  build_asmmap
  if [ "$SAVE" = 1 ]; then
    for sid in "${DB_SIDS[@]}"; do [ -n "$(dk "$sid" INSTANCE)" ] && DKV["$sid|V:PASOS"]="$OUTDIR/pasos_${sid}_${RUN_HOST}_${RUN_TS}.sql"; done
  fi
  # 1) el detalle se arma primero (calcula severidades y hallazgos); 2) el veredicto cruza todo; 3) el panel lo resume
  { render_cpu; render_who; render_mem; render_disk; render_fs_net
    for sid in "${DB_SIDS[@]}"; do render_db "$sid"; done; } > "$TMPD/body.txt"
  verdict_compute
  for sid in "${DB_SIDS[@]}"; do [ -n "$(dk "$sid" INSTANCE)" ] && gen_pasos "$sid"; done
  render_panel > "$TMPD/panel.txt"
  cat "$TMPD/panel.txt"
  render_header
  cat "$TMPD/body.txt"
  render_verdict
  echo
  echo "$LINE"
  printf ' Fin del diagnostico. Duracion de la medicion: %s s. Ninguna accion fue ejecutada sobre el SO ni la BD.\n' "$SECS"
  echo "$LINE"
}

resolve_instance() {
  [ "$SOLO_SO" = 1 ] && return 0
  detect_instances
  local dbs others want match
  dbs=$(awk -F'|' '$1=="BD" {printf "%s%s", (n++ ? ", " : ""), $2}' "$TMPD/instances")
  others=$(awk -F'|' '$1!="BD" {printf "%s%s (%s)", (n++ ? ", " : ""), $2, $1}' "$TMPD/instances")
  if [ -z "$dbs" ]; then
    echo "diag_consumo: no hay bases de datos corriendo en este servidor (ningun proceso ora_pmon_*). Se diagnostica solo el SO." >&2
    SOLO_SO=1; return 0
  fi
  if [ "$ALL_DB" = 1 ]; then ONLY_SID=""; SID_SRC="--todas"; return 0; fi
  want=$ONLY_SID
  if [ -z "$want" ] && [ -n "${ORACLE_SID:-}" ]; then want=$ORACLE_SID; SID_SRC="ORACLE_SID"; fi
  if [ -z "$want" ]; then
    {
      echo "diag_consumo: indique la instancia a diagnosticar."
      echo "   Bases de datos corriendo en este servidor : $dbs"
      [ -n "$others" ] && echo "   Otras instancias (no se diagnostican)    : $others"
      echo "   Ejemplo:   export ORACLE_SID=$(echo "$dbs" | cut -d, -f1) ; ./diag_consumo.sh"
      echo "   Opciones:  -s <instancia> | --todas (todas las BD) | --solo-so (solo sistema operativo)"
    } >&2
    exit 2
  fi
  match=$(awk -F'|' -v w="$want" '$1=="BD" && tolower($2)==tolower(w) {print $2; exit}' "$TMPD/instances")
  if [ -z "$match" ]; then
    {
      if awk -F'|' -v w="$want" '$1!="BD" && tolower($2)==tolower(w) {f=1} END {exit !f}' "$TMPD/instances"; then
        echo "diag_consumo: '$want' es una instancia ASM/GIMR, no una base de datos."
      else
        echo "diag_consumo: la instancia '$want' (${SID_SRC:-ORACLE_SID}) no esta corriendo en este servidor (no existe el proceso ora_pmon_$want)."
      fi
      echo "   Bases de datos corriendo en este servidor : $dbs"
      echo "   Ejemplo:   export ORACLE_SID=$(echo "$dbs" | cut -d, -f1) ; ./diag_consumo.sh"
    } >&2
    exit 2
  fi
  ONLY_SID=$match
}

main() {
  local f
  parse_args "$@"
  setup_colors
  TMPD=$(mktemp -d /tmp/diag_consumo.XXXXXX) || { echo "No se pudo crear el directorio temporal"; exit 1; }
  chmod 755 "$TMPD"
  trap 'rm -rf "$TMPD"' EXIT
  trap 'echo; echo "Interrumpido por el usuario."; exit 130' INT TERM
  exec 3>&2
  resolve_instance
  RUN_HOST=$(hostname -s 2>/dev/null || hostname); RUN_TS=$(date +%Y%m%d_%H%M%S)
  if [ "$SAVE" = 1 ]; then
    mkdir -p "$OUTDIR" 2>/dev/null
    if [ ! -w "$OUTDIR" ]; then OUTDIR="${HOME:-/tmp}/diag_consumo"; mkdir -p "$OUTDIR" 2>/dev/null || OUTDIR=/tmp; fi
  fi

  # Todo el reporte se arma en un archivo; en pantalla va solo el PANEL (o todo con -d).
  run_all > "$TMPD/report.raw" 2>&1
  if [ "$DETAIL" = 1 ] || [ ! -s "$TMPD/panel.txt" ]; then cat "$TMPD/report.raw"; else cat "$TMPD/panel.txt"; fi

  if [ "$SAVE" = 1 ]; then
    REPORT="$OUTDIR/diag_${RUN_HOST}_${RUN_TS}.txt"
    if sed 's/\x1b\[[0-9;]*m//g' "$TMPD/report.raw" > "$REPORT" 2>/dev/null; then
      printf ' %sDetalle completo%s (evidencia por seccion, cruce SO<->BD, hallazgos): %s\n' "$cB" "$cN" "$REPORT"
      [ "$DETAIL" = 1 ] || printf '   verlo ahora: less %s     |     en pantalla la proxima vez: ./diag_consumo.sh -d\n' "$REPORT"
      for f in "$OUTDIR"/pasos_*_"${RUN_HOST}_${RUN_TS}".sql; do
        [ -s "$f" ] && printf ' %sConsultas listas%s (solo SELECT, con alias claros): sqlplus / as sysdba @%s\n' "$cB" "$cN" "$f"
      done
      echo
    fi
  elif [ "$DETAIL" != 1 ]; then
    printf ' (Con --no-guardar el detalle tecnico no se conserva: use -d para verlo en pantalla.)\n\n'
  fi
}

main "$@"
