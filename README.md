# DIAG_CONSUMO

Diagnóstico en tiempo real del consumo de un servidor Linux con bases de datos Oracle. Responde en un solo panel, con evidencia, las preguntas que un DBA se hace en una sesión crítica por consumo alto:

1. ¿Está saturado el servidor?
2. ¿Quién consume: la BD, ASM, Grid, agentes u otro proceso?
3. ¿En qué gasta el tiempo la base de datos?
4. ¿Qué SQL o aplicación lo origina?
5. ¿Qué hacer, en qué orden, y cómo verificar cada acción?

**Solo diagnostica.** No ejecuta cambios: ni `KILL`, ni `ALTER`, ni DDL/DML, ni cambios de parámetros o del sistema operativo.

Versión actual: **2.0** (`./diag_consumo.sh -v`).

---

## Qué hace

El script trabaja en dos capas y cruza la información entre ambas:

| Capa | Qué mide | Cómo |
|---|---|---|
| **Sistema operativo** | CPU, carga, memoria, swap, disco (latencia y colas), sistemas de archivos, red, presión (PSI), eventos del OOM killer y procesos que más consumen | Lectura de `/proc` durante el tiempo de medición (no requiere `sar`, `mpstat` ni `iostat`) |
| **Base de datos Oracle** | Carga activa, tiempo de CPU vs. espera, eventos de espera, SQL con más CPU y lecturas, sesiones bloqueadoras, sesiones inactivas, conexiones y procesos, espacio, ASM, HugePages y alert log | Consultas `SELECT` a vistas `V$`, `GV$` y `DBA_` con tiempo máximo por consulta |

Durante la medición, el script muestrea cada segundo la BD (`V$SESSION`) y calcula deltas de `V$SQLSTATS`, `V$SYSSTAT` y `V$SYS_TIME_MODEL`. Si la BD tiene el Diagnostics Pack habilitado y no se usa `-n`, agrega la historia de `V$ACTIVE_SESSION_HISTORY`.

### Verificación cruzada

- **CPU:** compara la CPU que Linux mide en los procesos de la instancia con la CPU que reporta la propia BD. Si no coinciden, lo indica y recomienda repetir con más tiempo de medición (`-i 30`) antes de concluir.
- **Procesos:** asocia el PID del sistema operativo con la sesión (SID), el SQL_ID y la aplicación.

### Cómo se lee el resultado

El panel abre con un **estado** y una **causa principal** en una frase:

- `NORMAL`, `ATENCION` o `CRITICO`, por recurso.
- Las causas secundarias van debajo, una línea cada una.
- Cada acción recomendada trae:
  - **Cuándo:** `AHORA`, `PRONTO` o `PLANIFICAR`.
  - **Responsable.**
  - **Comando para verificar** antes de actuar.

El panel muestra las 4 acciones más importantes. El resto queda en el plan del detalle (`-d`) y en el reporte guardado.

Ejemplo de panel, con datos simulados:

```
  ● CRITICO   CPU saturada por la BD TEST (2.0 CPUs de 2).
              + BLOQUEO en TEST: inst 1 SID 333,4455 (APPFACT, INACTIVE hace 40m00s ...
              Verificacion cruzada SO/BD: COINCIDEN: el SO mide 2.0 CPUs ... y la BD reporta 1.9.

 1. ESTA SATURADO?
  CPU del servidor    ██████████████████████████      100%  [CRITICO]  2.0 de 2 CPUs · cola 1.15 por CPU
  Carga BD TEST       ██████████████████████████▶     145%  [CRITICO]  2.90 sesiones activas para 2 CPUs
  Conexiones TEST     ████████████████████████░░       93%  [CRITICO]  934 de 1000 procesos · 876 inactivas

 5. QUE HACER?
  2. [CRITICO]  Optimizar SQL 7xk2abcd1234f (facturacion-api): usa 1.7 CPUs y lee 85.0K bloques por ejecucion
     Cuando: PLANIFICAR, esfuerzo medio (indice o reescritura) · Responsable: Desarrollo + DBA
     Verificar: SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('7xk2abcd1234f',NULL,'TYPICAL +PEEKED_BINDS'));
```

---

## Quién puede ejecutarlo

| Rol | Puede ejecutarlo | Requisitos |
|---|---|---|
| **Usuario `oracle`** (dueño del ORACLE_HOME) | Sí, recomendado | Conexión por defecto `/ as sysdba` |
| **root** | Sí | El script ejecuta la parte de BD con `su` al dueño del proceso `pmon`. Si `su` no está permitido, use el usuario `oracle`. |
| **DBA con acceso SSH al servidor** y usuario de monitoreo | Sí | `DIAG_CONNECT="usuario/clave"`, con `SELECT_CATALOG_ROLE` (y `EXECUTE` sobre `DBMS_LOCK` si la BD es anterior a 18c) |
| **Usuario sin acceso a la BD** | Solo diagnóstico de SO | `--solo-so`. Si la conexión falla, el script lo indica y continúa con el SO. |

Quién decide las acciones: el script **no ejecuta acciones**. Los `KILL SESSION` que muestra son texto de referencia y solo se ejecutan a mano, con autorización del cliente.

---

## Requisitos

- Linux con `bash` (las versiones de `sh` se relanzan con bash automáticamente).
- Herramientas estándar: `awk`, `sed`, `ps`, `timeout`, `hostname`.
- Oracle: cliente `sqlplus` disponible en el `ORACLE_HOME` de la instancia.
- Terminal UTF-8 para los gráficos. Si no la tiene, use `--ascii`.

---

## Paso a paso

### 1. Copiar el script al servidor

```bash
# Como el usuario oracle (o el usuario que lo administre)
mkdir -p ~/bin
cp diag_consumo.sh ~/bin/
chmod 750 ~/bin/diag_consumo.sh
```

### 2. Revisar la versión

```bash
~/bin/diag_consumo.sh -v
```

### 3. Indicar la instancia

El script usa `ORACLE_SID`, igual que `sqlplus`:

```bash
export ORACLE_SID=rrhh
```

Para analizar otra instancia del mismo servidor sin cambiar la variable, use `-s`:

```bash
~/bin/diag_consumo.sh -s sinergy
```

### 4. Ejecutar el panel

```bash
~/bin/diag_consumo.sh
```

Tarda unos 20 segundos (10 de medición de SO y BD). Lea el panel de arriba hacia abajo: estado, causa principal, luego las secciones 1 a 5.

### 5. Ver el detalle técnico cuando haga falta

```bash
~/bin/diag_consumo.sh -d
```

Muestra el panel y el detalle completo: evidencia por sección, cruce SO/BD, historia y notas explicativas. El reporte completo queda guardado en `/tmp/diag_consumo` (cambie la carpeta con `-o DIR`).

### 6. Consultar la guía sin ejecutar diagnóstico

```bash
~/bin/diag_consumo.sh --glosario
```

Explica cómo leer el panel, qué significa cada métrica del SO y los eventos de espera de Oracle.

### 7. Ajustar la medición según el caso

| Necesidad | Comando |
|---|---|
| Medir más tiempo (para confirmar un pico) | `./diag_consumo.sh -i 30 -m 30` |
| BD sin Diagnostics Pack | `./diag_consumo.sh -n` |
| Consultas largas desde 5 min | `./diag_consumo.sh -l 5` |
| Sesiones inactivas de más de 60 min | `./diag_consumo.sh --inactivas 60` |
| Solo sistema operativo | `./diag_consumo.sh --solo-so` |
| Todas las BD del servidor | `./diag_consumo.sh --todas` |
| Terminal sin UTF-8 (PuTTY, etc.) | `./diag_consumo.sh --ascii` |
| Usuario de monitoreo | `DIAG_CONNECT="usuario/clave" ./diag_consumo.sh` |
| Carpeta de reportes propia | `./diag_consumo.sh -o /ruta/reportes` |
| Sin guardar reporte | `./diag_consumo.sh --no-guardar` |

### 8. Revisar el reporte y los pasos de seguimiento

Cada ejecución guarda:

- Un **reporte de texto** con todo el diagnóstico.
- Un archivo **`pasos_<BD>_<host>_<fecha>.sql`** con consultas de seguimiento. Contiene solo `SELECT`. Los `KILL SESSION` que aparezcan son texto de referencia.

---

## Opciones

| Opción | Descripción |
|---|---|
| `-s SID` | Instancia a analizar, sin cambiar `ORACLE_SID` |
| `-d`, `--detalle` | Panel + detalle técnico completo en pantalla |
| `-q`, `--experto` | Detalle sin notas didácticas |
| `-i N` | Segundos de medición (por defecto 10) |
| `-m N` | Minutos de historia ASH (por defecto 10) |
| `-n`, `--sin-ash` | No usar ASH (BD sin Diagnostics Pack) |
| `-l N` | Consultas "largas", desde N minutos (por defecto 10) |
| `--inactivas N` | Sesiones INACTIVE de más de N minutos (por defecto 30) |
| `--todas` | Analizar todas las BD del servidor |
| `--solo-so` | Solo sistema operativo |
| `--ascii` | Sin caracteres gráficos |
| `-o DIR` | Carpeta del reporte (por defecto `/tmp/diag_consumo`) |
| `--no-guardar` | No guardar reporte |
| `--glosario` | Guía de lectura |
| `-v`, `--version` | Versión |
| `-h`, `--help` | Ayuda |

Variables de entorno: `ORACLE_SID`, `DIAG_CONNECT`, `DIAG_ASCII=1` y `NO_COLOR` (desactiva los colores).

---

## Seguridad para producción

- Solo ejecuta `SELECT` sobre vistas `V$`, `GV$` y `DBA_`, y lee `/proc`.
- Marca su sesión con el `MODULE` **`DIAG_CONSUMO`**, para identificarla en la BD.
- Cada consulta tiene tiempo máximo. Si la BD no responde, lo reporta como hallazgo y continúa con el SO.
- Los temporales van a `/tmp` y se borran al salir. El reporte y los pasos de seguimiento se guardan en la carpeta indicada.
- Ningún comando se ejecuta sobre el sistema ni sobre la BD. Las acciones son solo recomendaciones.

---

## Limitaciones conocidas

Validado en un entorno simulado (instancia de prueba con datos de ejemplo). Antes de usarlo en una sesión crítica, pruébelo en un servidor no crítico. Aún no está verificado en:

- RAC, ASM y Standard Edition 2 (límite de 16 hilos).
- Ejecución como root con `su`.
- HugePages y NFS.
- Rutas que dependen del Diagnostics Pack (ASH y AWR).
- PSI en RHEL 8: requiere `psi=1` en el arranque del kernel. Si no está activo, la línea de presión no aparece.
- Símbolos gráficos en PuTTY: use `--ascii`.

---

## Mantenimiento

- Versión del script: `DIAG_VERSION` en la cabecera de `diag_consumo.sh`.
- Cambios: revisar con `bash -n diag_consumo.sh` antes de publicar.
- Responsable del repositorio: equipo DBA (`kaizen-dayro`).
