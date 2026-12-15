# Arquitectura Técnica Detallada de CucuDrive

Este documento detalla el funcionamiento interno del motor de sincronización, los protocolos OAuth 2.0 y Google Drive API v3, y los canales nativos de Linux y Android.

---

## 1. Motor de Sincronización y Deduplicación MD5 (`app/lib/sync_engine.dart`)

### 1.1 Ciclo `synchronizeNow()`
1. **Autenticación y Cuota (`getAccountAbout`):**
   - Consulta `/drive/v3/about?fields=user(displayName,emailAddress),storageQuota(limit,usage)`.
   - Si el `accessToken` ha caducado (o está a menos de 2 minutos de expirar), `GoogleDriveApiClient._authHeaders()` lo renueva automáticamente usando el `refreshToken` contra `https://oauth2.googleapis.com/token` y persiste el nuevo token en `ajustes.json`.
2. **Escaneo Local (`_scanLocalTree`):**
   - Recorre `localSyncPath` (`~/CucuDrive` en Ubuntu; `/storage/emulated/0/DCIM/Camera` en Android cuando `canScanLocalForAutoUpload` es `true`).
   - Ignora ficheros ocultos (`.*`) y temporales de descarga (`*.cucutmp`).
   - Antes de calcular el hash MD5 de cada archivo con `Md5Cache.hashFile`, comprueba si en `_entries` (cargado de `sync_index.json`) ya figura ese mismo `relativePath` con igual `size` y `modifiedAt` (±1 s). De ser así, alimenta `Md5Cache.seed(...)` para evitar lecturas innecesarias de disco.
3. **Escaneo Remoto (`listRemoteTree`):**
   - Asegura la existencia de la carpeta raíz remota (`_ensureRootSyncFolder`, por defecto `CucuDrive`, o `'root'` si se configura `/`).
   - Descarga la lista de archivos y carpetas no eliminados (`trashed = false`) paginando de 1000 en 1000 con `fields=nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents)`.
   - Construye en memoria el árbol relativo a `rootId` ignorando documentos nativos web de Google Docs (`application/vnd.google-apps.*` que no sean carpetas) ya que no poseen binario directo ni `md5Checksum`.
4. **Cálculo previo del lote (`plannedBytes` y `plannedFiles`):**
   - Calcula cuántos bytes y archivos van a requerir transferencia real de red para mostrar el porcentaje (`_syncProgress`), velocidad en `MB/s` (`_currentSpeedBytesPerSec`) y tiempo restante estimado (`_estimatedRemaining`).
5. **Reconciliación elemento a elemento (`allPaths`):**
   - **Caso A (Carpetas):** Crea o vincula carpetas en ambos sentidos (o las elimina si fueron borradas en un extremo tras haber estado sincronizadas).
   - **Caso B (Archivo presente en Local y en Nube):**
     - Si `local.md5 == remote.md5Checksum`:
       - **Deduplicación MD5:** Si no estaban previamente vinculados con ese hash, incrementa `filesSkippedByHash` y `bytesSavedByHash`, registra un evento `ActivityKind.skippedSameHash` y los vincula sin transferir un solo byte.
     - Si `local.md5 != remote.md5Checksum`:
       - Si `remote.size == 0 && local.size > 0` (`isInterruptedRemoteStub`) o si `prev.syncedMd5 == remoteMd5` (`onlyLocalChanged`): sube la versión local sobrescribiendo `existingDriveId: remote.id`.
       - Si `prev.syncedMd5 == localMd5` (`onlyRemoteChanged`): descarga la versión remota a un fichero temporal `.cucutmp` y lo renombra atómicamente.
       - En caso contrario: ejecuta `_resolveConflict` según `ConflictPolicy` (`keepBoth` renombra la copia local a `nombre (conflicto PC YYYY-MM-DD).ext` y sube ambas; `newestWins` conserva la de mayor `modifiedAt`).
   - **Caso C (Archivo solo en Local):**
     - Si `prev != null && prev.syncedMd5 == local.md5` (y no estamos en `uploadOnlyMode`): significa que fue borrado en Google Drive; mueve el archivo local a `papelera_local/` por seguridad antes de borrarlo de `~/CucuDrive`.
     - En caso contrario: es un archivo nuevo local; lo sube en streaming a Google Drive y guarda inmediatamente `sync_index.json`.
   - **Caso D (Archivo solo en Nube):**
     - En Android (`uploadOnlyMode = true`): lo mantiene en `_entries` para mostrarlo en el explorador y permitir abrirlo/descargarlo bajo demanda.
     - En escritorio (`uploadOnlyMode = false`): si estaba en `prev`, significa que el usuario lo borró localmente en su PC y se envía a la papelera de Drive (`trashed = true`); si no estaba en `prev`, es nuevo en la nube y se descarga a `~/CucuDrive`.

---

## 2. OAuth 2.0 y Vinculación Multi-Dispositivo (`app/lib/drive_client.dart` y `oauth_screen.dart`)

### 2.1 Vinculación interactiva por navegador (`authorizeInteractive`)
- Levanta un `HttpServer.bind(InternetAddress.loopbackIPv4, 0)` en un puerto efímero local (`http://localhost:<puerto>`).
- Abre `https://accounts.google.com/o/oauth2/v2/auth` con `scope=https://www.googleapis.com/auth/drive`, `access_type=offline` y `prompt=consent`.
- Recibe el parámetro `code` en el servidor loopback, devuelve una página HTML de confirmación y canjea el `code` en `https://oauth2.googleapis.com/token` para obtener `accessToken` y `refreshToken`.

### 2.2 Vinculación sin navegador mediante Clave de Sesión (`CUCU1:...`) o `.json`
- Pensado para instalar CucuDrive en dispositivos secundarios (por ejemplo, el teléfono Android o el PC de un familiar) donde **no** se quiere iniciar sesión con la cuenta de Google principal en el navegador ni añadir la cuenta de Google al sistema Android.
- **Formato `CUCU1:` (`exportSessionBundleCode`):**
  Prefijo `CUCU1:` seguido de un JSON codificado en `base64Url`:
  ```json
  {
    "v": 1,
    "email": "usuario@gmail.com",
    "folder": "CucuDrive",
    "cfg": {
      "clientId": "...",
      "clientSecret": "...",
      "projectId": "..."
    },
    "tok": {
      "accessToken": "...",
      "refreshToken": "...",
      "expiresAt": "2026-11-16T12:00:00.000Z"
    }
  }
  ```
- **Importación (`importSessionBundle`):**
  Acepta indistintamente cadenas `CUCU1:...`, archivos `cucudrive-sesion.json` exportados desde la UI o incluso el contenido directo de `ajustes.json`.

---

## 3. Canales Nativos de Plataforma

### 3.1 Canal Linux GTK (`cucu/window`)
Definido en `app/linux/runner/my_application.cc` y consumido en `app/lib/window_bar.dart`:
- `setDark(bool)`: Cambia `gtk-application-prefer-dark-theme` para que la barra de título nativa de Ubuntu coincida con el tema de CucuDrive.
- `setCloseToBackground(bool)`: Cuando está activo (`true` por defecto), intercepta la señal `delete-event` de la ventana GTK y ejecuta `gtk_Window_iconify` en lugar de destruir el proceso, manteniendo la vigilancia `inotify` activa en segundo plano.
- `minimizeWindow()`: Minimiza la ventana bajo petición de la UI.

### 3.2 Canal Android (`cucu/android`)
Definido en `app/android/app/src/main/kotlin/com/cucudrive/app/MainActivity.kt`:
- `hasStoragePermission` / `requestStoragePermission`: Comprueba y solicita `Environment.isExternalStorageManager()` (`MANAGE_EXTERNAL_STORAGE` en Android 11+) o `READ_EXTERNAL_STORAGE`/`WRITE_EXTERNAL_STORAGE` en versiones anteriores.
- `isWifiConnected`: Verifica mediante `ConnectivityManager` y `NetworkCapabilities.TRANSPORT_WIFI` si el móvil está conectado por Wi-Fi antes de ejecutar subidas automáticas de la cámara.
- `openUrl(String)`: Abre el navegador externo mediante `Intent.ACTION_VIEW`.
- `openFile(String)`: Abre un archivo descargado con la aplicación nativa correspondiente de Android usando un `FileProvider` (`${applicationId}.fileprovider`) y `Intent.FLAG_GRANT_READ_URI_PERMISSION`.
- `getRecentMediaFiles`: Consulta el `MediaStore` nativo de Android filtrando fotos con `IS_PENDING = 0` para asegurar que las fotos tomadas con la cámara han terminado de escribirse en el almacenamiento antes de subirlas.

---

## 4. Vigilancia Local y Sondeo Inteligente Adaptativo

### 4.1 Inotify Recursivo en Linux (`_RecursiveDirectoryWatcher`)
- La llamada estándar `Directory.watch(recursive: true)` en Dart bajo Linux no se propaga a subcarpetas debido a la naturaleza de la llamada `inotify_add_watch`.
- `_RecursiveDirectoryWatcher` resuelve esto recorriendo de forma no bloqueante todas las carpetas y subcarpetas existentes y suscribiéndolas individualmente.
- Detecta dinámicamente la creación de nuevas carpetas y las incorpora de inmediato a la red de vigilancia.
- Aplica un temporizador de *debouncing* (1.000 ms) para esperar a que las escrituras masivas de disco se asienten antes de lanzar la sincronización.

### 4.2 Sondeo Inteligente Adaptativo (15s / 45s / 120s)
En lugar de saturar la CPU o la red con un intervalo fijo, CucuDrive adapta la frecuencia de consulta a `changes.list`:
- **15 segundos:** Cuando se han detectado cambios recientes (en local o en Google Drive).
- **45 segundos:** Intervalo estándar tras 3 ciclos consecutivos sin actividad.
- **120 segundos:** Modo de reposo y ahorro energético tras 10 ciclos tranquilos (~10 min).
- Cualquier interacción o evento del disco reactiva inmediatamente el modo activo (15 s).

### 4.3 Comprobación Silenciosa (`isBackground = true`)
- Al ejecutarse en segundo plano, la comprobación **no altera la interfaz visual** (`_isSyncing = false`).
- Realiza una inspección local ultrarrápida con `_hasLocalChangesSilent()` (revisa `stat.size` y `stat.modified` en <10 ms).
- Si no hay archivos reales que subir o descargar (`plannedFiles == 0`), no muestra mensajes de «Consultando…», no activa barras de progreso y la interfaz permanece en reposo absoluto («Al día · Todo sincronizado»).
- `_scanLocalTree` recibe `isBackground`: en segundo plano tiene prohibido emitir progreso porcentual («Indexando archivos locales...») a la UI para evitar parpadeos visuales al usuario.

---

## 5. Bandeja del Sistema (Tray) en Linux Desktop

- Utiliza `tray_manager` con iconos nativos ubicados en `app/assets/tray/`:
  - `tray_ok.png`: Icono verde que indica estado «Al día · Todo sincronizado».
  - `tray_sync.png`: Icono animado/azul que indica transferencias en curso.
- **Menú contextual interactivo:**
  - *Abrir CucuDrive:* Restaura la ventana si estaba oculta o minimizada.
  - *Sincronizar ahora:* Fuerza un escaneo manual inmediato.
  - *Pausar / Reanudar sincronización.*
  - *Abrir ~/CucuDrive:* Abre el gestor de archivos nativo de Linux (Nautilus, Dolphin, Nemo).
  - *Salir completamente:* Cierra el proceso liberando todos los recursos (`exit(0)`).

---

## 6. Control de Integridad y Supresión de Eco

### 6.1 Control de Integridad Criptográfico
1. **Validación de tamaño:** En descargas, se escribe en streaming a un fichero `.cucutmp`. Se valida `receivedBytes == expectedSize` antes de reemplazar el archivo original.
2. **Validación MD5 cruzada:** Tras la descarga, se calcula el hash MD5 local y se compara contra el `md5Checksum` emitido por Google Drive. Si no coincide, se elimina el archivo descargado y se reintenta para evitar archivos corruptos.

### 6.2 Supresión de Eco y Prevención de Resurrección
- **Token post-operación:** Al terminar de subir archivos, tras `trashEntry()` y tras confirmar borrados con `confirmShieldDeletions()`, `_lastPageToken` se actualiza inmediatamente con `getStartPageToken()`, evitando que `changes.list` devuelva como novedad las eliminaciones o transferencias que la propia app acaba de procesar.
- **Triple coincidencia de hash (`localMd5 == remoteMd5 == syncedMd5`):** Si Google Drive envía una notificación retardada de un archivo ya sincronizado, CucuDrive comprueba que el hash es idéntico y lo descarta con 0 bytes transferidos.
- **Caché de lápidas (`_recentlyDeletedPaths`):** Guarda las rutas eliminadas durante 10 minutos para evitar que la latencia de propagación de Google Drive las vuelva a crear.
- **Filtrado en inotify:** `_localWatcher` ignora eventos de inotify sobre rutas en `_recentlyDeletedPaths` generadas por las operaciones locales de la aplicación.

---

## 7. Escudo de Seguridad contra Borrado Masivo (Circuit Breaker)

Para prevenir desastres por borrados masivos involuntarios (ej. `rm -rf`, desmonte de disco o errores de usuario), CucuDrive implementa un disyuntor automático (*Circuit Breaker*):

### 7.1 Detección con Umbral Adaptativo
- Si en una pasada se detecta la eliminación de más de 20 elementos o más del 10% del total indexado (hasta un límite de 500), el escudo **bloquea automáticamente la eliminación remota**.
- **Separación de Archivos y Carpetas:**
  - `isMassRemoteFileDeletion = plannedRemoteFileDeletions > massFileDeletionLimit`
  - `isMassRemoteFolderDeletion = plannedRemoteFolderDeletions > massFolderDeletionLimit`
  - Esta separación garantiza que si el usuario elimina cientos de carpetas vacías (como restos de compilaciones `build/` o carpetas empaquetadas en `.tar.gz`), los archivos individuales (fotos de cámara, documentos recién borrados) **no quedan retenidos** y se eliminan en la nube al instante.

### 7.2 Interfaz de Usuario y Resolución con 1 Clic
- Los elementos protegidos se guardan en `_shieldBlockedRemoteFolderPaths` y `_shieldBlockedRemoteFilePaths`.
- La pantalla principal y la pestaña Actividad muestran una tarjeta destacada con las carpetas principales afectadas (`shieldBlockedTopDirectories`).
- **Visor interactivo (`_showShieldDetailsDialog`):**
  - Buscador reactivo por nombre o ruta.
  - Filtro por pestañas (*Todos*, *Carpetas*, *Archivos*).
  - Lista desplazable con iconos diferenciados, rutas relativas y tamaños.
- **Resolución:**
  - **`confirmShieldDeletions()`:** Envía por lotes concurrentes los elementos a la papelera de Google Drive, limpia el índice y avanza `_lastPageToken`.
  - **`restoreShieldBlockedItems()`:** Recrea las carpetas locales y vuelve a descargar los ficheros desde Google Drive a `~/CucuDrive`.
- `_hasLocalChangesSilent()` omite las rutas bloqueadas para no despertar el ciclo de sincronización en bucle mientras el usuario evalúa su decisión.

---

## 8. Arranque Instantáneo y Silencioso Estilo pCloud / Dropbox (`performFastCheck`)

Para proporcionar una experiencia de usuario idéntica a clientes de sincronización profesionales como pCloud, Dropbox o Google Drive for Desktop:

### 8.1 Inicialización de Estado Inmediata (< 0.1 s)
- Al abrir CucuDrive, `AppState.init()` lee `sync_index.json` en memoria y establece inmediatamente el estado visual como **«Al día · X elementos»** con la píldora verde (`_isSyncing = false`).
- La ventana GTK en Linux o la vista Flutter en Android se dibuja de forma instantánea sin mostrar pantallas de carga o mensajes de «Consultando índice».

### 8.2 Comprobación Rápida en Segundo Plano (`performFastCheck`)
En lugar de recorrer recursivamente todo el árbol de Google Drive (lo que requeriría 26 peticiones HTTP secuenciales para 26.000 archivos):
1. **Verificación remota instantánea:** Llama a `/drive/v3/changes?pageToken=<lastPageToken>`. Si no ha habido modificaciones en la cuenta de Google Drive, Google devuelve `changes: []` en ~150 ms con 1 sola llamada HTTP.
2. **Verificación local silenciosa (`_hasLocalChangesSilent`):** Recorre el árbol local usando `stat()` en disco (<10 ms). Compara tamaño y fecha de modificación con `_entries`, ignorando lápidas recientes (`_recentlyDeletedPaths`) y elementos protegidos por el escudo.
3. **Cero parpadeo:** Si `!res.hasChanges && !hasLocalChanges`, la aplicación no ejecuta ninguna transferencia, no modifica el estado visual y permanece en verde («Al día»).
4. **Reacción ante novedades:** Si se detectan cambios remotos o locales, se dispara `synchronizeNow(isBackground: true)` para transferir únicamente los elementos afectados sin alertar innecesariamente al usuario salvo que haya archivos en progreso.
5. **Reanudación en Android:** El mismo mecanismo se invoca al volver a primer plano desde otra aplicación (`didChangeAppLifecycleState: resumed`), evitando bloqueos o parpadeos repetitivos.

---

## 9. Reconciliación Incremental Directa (Delta Updates en <1.5 s)

Para evitar demoras de 1 a 2 minutos al sincronizar archivos pequeños o cambios puntuales en colecciones de decenas de miles de archivos (donde `listRemoteTree` requeriría hasta 68 segundos consultando 59 páginas de la API de Drive):

### 9.1 Sincronización Descendente Incremental (`_applyIncrementalRemoteChanges`)
- **Consulta atómica (`changes.list`):** Obtiene únicamente los archivos modificados o eliminados desde `_lastPageToken` en una sola llamada HTTP.
- **Procesamiento de Lotes Pequeños (≤ 50 elementos):** Si hay pocos cambios pendientes, CucuDrive los aplica directamente sobre disco y sobre `_entries` sin invocar `listRemoteTree`.
- **Protección contra versiones desactualizadas de la nube (`isAfter`):** Si un archivo local fue modificado más recientemente que la marca de tiempo del cambio devuelto por Google Drive, CucuDrive no sobrescribe el archivo local; encola la versión local para subida incremental.
- **Deduplicación por MD5:** Si el archivo local en disco ya posee el mismo hash MD5 que el reportado por Google Drive, se omite la descarga consumiendo 0 bytes.
- **Validación flexible de stream HTTP:** En `downloadFile()`, la verificación de integridad valida contra `streamedResp.contentLength` (la cabecera HTTP real del servidor) en lugar de un tamaño estático obsoleto de metadatos, evitando excepciones por desfases transitorios en Google Drive.

### 9.2 Sincronización Ascendente Incremental (`_applyIncrementalLocalChanges`)
- **Subida directa sin consulta remota:** Cuando se detecta un cambio local (por inotify o sondeo silencioso), CucuDrive sube directamente el archivo a Google Drive mediante `PATCH` / resumable upload (`existingDriveId`).
- **Comprobación de MD5 para archivos pequeños (< 10 MB):** Si un archivo tiene tamaño idéntico o fecha similar, CucuDrive calcula el hash MD5 local en milisegundos para garantizar que ningún cambio en bases de datos SQLite, notas o bases de datos KeePassXC pase desapercibido.
- **Avance de Token:** Nada más completarse la subida, se avanza `_lastPageToken` llamando a `getStartPageToken()` para neutralizar el eco de la propia subida en los ciclos siguientes.

---

## 10. Vigilancia de Disco de Alta Reactividad (`_RecursiveDirectoryWatcher` + `rsync` y Guardados Atómicos)

### 10.1 Limitación de inotify en Linux y Solución Recursiva Dinámica
- La función estándar `Directory.watch(recursive: true)` en Linux solo vigila el directorio raíz debido a que inotify no es recursivo por diseño a nivel de kernel.
- `_RecursiveDirectoryWatcher` recorre asíncronamente el árbol al arrancar, suscribe cada subdirectorio y escucha eventos `FileSystemCreateEvent` y `FileSystemMoveEvent` para suscribir automáticamente nuevas carpetas y desuscribir (`_unwatchDir`) las eliminadas o movidas.

### 10.2 Guardados Atómicos y Sincronizaciones con `rsync` (`FileSystemMoveEvent`)
- **Comportamiento de aplicaciones de escritorio y `rsync`:** Aplicaciones como KeePassXC, LibreOffice, Gedit y herramientas CLI como `rsync` no escriben directamente sobre el archivo destino; crean un archivo temporal (frecuentemente oculto, como `.archivo.XXXXXX` en `rsync` o `.tmp`) y lo renombran atómicamente con `rename()`.
- **Soporte de `destination` en CucuDrive:**
  - En Dart, `FileSystemMoveEvent.path` es la ruta de origen (el temporal oculto), mientras que `FileSystemMoveEvent.destination` es el archivo final real.
  - El vigilante `_restartLocalWatcher()` examina tanto `event.path` como `event.destination`.
  - Descarta el archivo temporal pero encola inmediatamente la ruta de destino final en `_pendingLocalEvents`.
- **Filtro de archivos de bloqueo:** Ignora archivos de bloqueo o intercambio (`.swp`, `.swx`, `*.lock`, `~*`, `*.tmp`, `*.cucutmp`) para no saturar la nube ni generar conflictos transitorios.

---

## 11. Resiliencia y Casos Extremos en la Sincronización (Edge Cases)

| Caso extremo | Riesgo habitual | Solución en CucuDrive |
| :--- | :--- | :--- |
| **Escritura continua (ej. copia grande en curso)** | Subida de archivos truncados o a medio escribir. | Doble barrera: reinicio de temporizador *debounce* (1000 ms) en cada evento de escritura y comprobación de estabilidad de tamaño (`stat.size`) antes de iniciar la transmisión. |
| **Bases de datos y archivos de bloqueo** | Saturación de archivos efímeros (`*.lock`, `.~lock.*`). | Exclusión nativa de patrones de bloqueo y temporales en el vigilante y escaneo local. |
| **Enlaces simbólicos (Symlinks)** | Bucles infinitos en carpetas recursivas o sincronización de `/`. | Uso estricto de `followLinks: false` en todos los recorridos de directorios locales. |
| **Archivos duplicados en Google Drive** | Conflictos por nombres idénticos en la misma carpeta remota. | Búsqueda por carpeta padre y limpieza automática enviando IDs duplicados obsoletos a la papelera remota (`trashRemoteItem`). |
| **Documentos nativos de Google Workspace** | Descarga de archivos vacíos de 0 bytes sin binario. | Detección de tipos MIME `application/vnd.google-apps.*` y exclusión de descargas binarias directas. |
| **Cortes de red o suspensión del PC** | Corrupción del índice o bloqueos permanentes. | Reintentos exponenciales con `_withRetry` (800 ms, 1800 ms, 3800 ms) y preservación del índice sin alterar el estado local. |
| **Borrados masivos involuntarios** | Vaciado accidental de la nube por scripts o fallos de disco. | Escudo de seguridad (Safety Shield / Circuit Breaker) con visor interactivo y confirmación explícita. |
| **Límite de `inotify max_user_watches`** | Carpetas no vigiladas al superar los límites del kernel. | En sincronización: sondeo adaptativo silencioso (`_findLocalChangesSilent`). En Backups con Journal (`BackupJournalManager`): presupuesto seguro (`max_user_watches - 2048`), *fallback* automático a escaneo incremental estándar y aviso leve en la tarjeta del plan + `cucudrive.log`. |

---

## 12. Subida Resumable por Bloques (Chunked Resumable Upload) y Control de Memoria

### 12.1 Problemática del Streaming sin Contrapresión en Dart
- Si se leen archivos de varios gigabytes (como imágenes ISO, vídeos 4K o archivos `.tar.gz`) mediante `localFile.openRead()` y se introducen en un `http.StreamedRequest`, la lectura de disco (a velocidades NVMe/SSD de >500 MB/s) satura el búfer interno del *StreamController* en cuestión de segundos.
- Esto provocaba dos problemas críticos:
  1. **Explosión de memoria RAM:** El proceso podía acumular 6 GB o más de memoria residente (*RSS*).
  2. **Reporte falso de progreso:** La lectura de disco terminaba en pocos segundos, reportando 100% transferido y un tiempo estimado de `< 1 segundo`, cuando en realidad la tarjeta de red apenas había transmitido el primer 5% a la velocidad real de subida (~10 MB/s), dejando la interfaz aparentemente congelada.

### 12.2 Protocolo de Bloques Adaptativos de CucuDrive
CucuDrive implementa el estándar completo de **Google Drive Resumable Upload** con fragmentación estricta:
1. **Alineación a 256 KiB:** Cada bloque intermedio es un múltiplo exacto de 256 KiB (`262,144` bytes), conforme a la especificación de Google Drive API v3.
2. **Tamaños adaptativos:**
   - **Archivos pequeños (≤ 8 MiB):** Se envían en un único bloque directo (`Content-Range: bytes 0-(total-1)/total`), completándose en una sola petición HTTP sin sobrecarga de fragmentación.
   - **Archivos medianos (< 128 MiB):** Bloques de 8 MiB (32 × 256 KiB).
   - **Archivos grandes (≥ 128 MiB):** Bloques de 16 MiB (64 × 256 KiB).
3. **Lectura por demanda con `RandomAccessFile`:**
   - Solo se lee del disco el bloque actual de 8 a 16 MiB, manteniendo el consumo de memoria RAM estrictamente acotado en **~20 MB** en todo momento.
4. **Progreso 100% verificado en red:**
   - El progreso solo avanza cuando Google Drive confirma la recepción de cada bloque respondiendo `HTTP 308 (Resume Incomplete)` con la cabecera `Range: bytes=0-<último_byte>`.
5. **Reanudación ante cortes y fallos transitorios:**
   - Si un bloque falla por microdesconexión, CucuDrive consulta el estado con `Content-Range: bytes */totalBytes` y `Content-Length: 0`. Google responde con el rango confirmado exacto y CucuDrive continúa desde ahí sin tener que volver a subir gigabytes desde cero.
6. **Estado de verificación en la nube:**
   - Una vez transferido el 100% de los bytes a la red, Google Drive requiere entre 30 y 60 segundos para calcular el hash MD5 en sus servidores. Durante esa fase, la interfaz sustituye el engañoso «< 1 segundo» por **«Verificando en Google Drive: <archivo>…»** y **«Estado: Procesando y verificando en la nube…»**, garantizando total claridad para el usuario.
7. **Persistencia de sesión entre reinicios y cierres del proceso (`subidas_activas.json`):**
   - La URL de sesión (`sessionUri`) devuelta por Google Drive es válida durante 7 días. CucuDrive la persiste en disco junto con el tamaño y la fecha del archivo.
   - Si el proceso se mata o el equipo se apaga en mitad de una subida de 6.6 GB, al reabrir CucuDrive se recupera la sesión, se consulta el estado con `Content-Range: bytes */total` y **la subida se reanuda inmediatamente desde el último byte que Google tenía**, sin volver a empezar desde 0 bytes. Al terminar la subida, la sesión se limpia automáticamente.

---

## 13. Arquitectura Concurrente de Doble Canal (Descargas en Paralelo durante Subidas Grandes)

### 13.1 El Problema de la Exclusión Mutua Monolítica
- Tradicionalmente, un motor de sincronización simple bloquea todas las demás operaciones cuando una transferencia está activa (`if (_isSyncing) return;`).
- En archivos gigantescos (como imágenes ISO de 6 GB, copias de seguridad o vídeos 4K que tardan 10–20 minutos en subirse), esto provocaba que CucuDrive quedara «sordo» ante los cambios en la nube: si el usuario tomaba una foto en su móvil o modificaba un documento en Google Drive Web, la foto no se descargaba en el PC hasta que terminaba la subida de la ISO.

### 13.2 Desacoplamiento y Ejecución Concurrente Full-Duplex (Estilo pCloud/Dropbox)
1. **Canal de Sondeo Continuo:**
   - `_cloudPollTimer` consulta Google Drive (`checkChangesSince(_lastPageToken)`) cada 10–15 segundos de forma ininterrumpida, **incluso mientras se está subiendo un archivo grande**.
   - La petición HTTP GET a `/drive/v3/changes` consume ~150 ms y no interfiere con el streaming de subida.
2. **Descargas Delta Concurrentes:**
   - Si se detectan cambios pequeños (≤ 50 elementos, como fotos en `Subidas automáticas/`), `_applyIncrementalRemoteChanges` se ejecuta en paralelo con `_isApplyingRemoteChanges = true`.
   - La conexión de red en Linux maneja independientemente el canal de subida (TX) y el de bajada (RX).
3. **Aislamiento y Prevención de Colisiones:**
   - `_applyIncrementalRemoteChanges` verifica `_currentTransferFile`: si el cambio remoto pertenece al mismo archivo que se está subiendo, se omite para evitar que subida y descarga colisionen.
   - La interfaz mantiene el reporte de subida en la barra de progreso principal y registra la descarga del archivo remoto de inmediato en el historial de actividad y en el disco local (`~/CucuDrive`).
4. **Reconciliación Masiva Pospuesta:**
   - Si los cambios remotos superan los 50 elementos (ej. reestructuración de miles de archivos), se marca `_pendingSyncAfterCurrent = true` para que la reconciliación exhaustiva espere a la finalización de la subida actual.

---

## 14. Paradigma de Interfaz: Centro de Sincronización en Escritorio vs. Explorador Remoto en Android

### 14.1 Justificación Funcional
- **En Linux Desktop:** Los archivos de `~/CucuDrive` ya están en el sistema de archivos local (`ext4`). Presentar un explorador de archivos dentro de la propia aplicación resulta redundante e incómodo para el usuario, que ya utiliza su gestor de archivos habitual (**Nautilus / GNOME Files**) para ver miniaturas, ordenar, arrastrar y abrir con sus aplicaciones predeterminadas.
- **En Android:** El almacenamiento local es limitado y opera bajo `uploadOnlyMode` (subiendo fotos de `DCIM/Camera`), por lo que los usuarios necesitan poder explorar todo su repositorio en Google Drive y descargar o previsualizar archivos bajo demanda.

### 14.2 Centro de Sincronización de Escritorio (`_buildDesktopSyncTab`)
En lugar de un árbol de ficheros, la vista principal de CucuDrive para Linux proporciona un panel de control centrado en la sincronización:
1. **Tarjeta Hero de Estado y Almacenamiento:**
   - Indicador semántico de estado («Todo está al día», «Sincronizando…», «En pausa», «Atención»).
   - Barra de uso de cuota de Google Drive con porcentaje y alerta de espacio.
   - Resumen del ahorro en red obtenido por deduplicación MD5 y estado de vigilancia `inotify` en tiempo real.
2. **Accesos Directos en la Barra Superior:**
   - **`[Abrir ~/CucuDrive]`:** Ejecuta `xdg-open` abriendo directamente Nautilus en la carpeta local.
   - **`[Drive Web]`:** Abre la carpeta remota de CucuDrive en el navegador por defecto.
3. **Barra de Transferencias en Vivo:**
   - Se muestra dinámicamente durante cualquier subida o descarga activa con velocidad en MB/s, porcentaje, tiempo restante (ETA) y aviso de verificación en la nube.
4. **Feed de Actividad Reciente:**
   - Muestra los últimos eventos de transferencia con accesos directos para abrir el archivo o mostrarlo en su carpeta contenedora.
5. **Visor de Metadatos Bajo Demanda:**
   - Un enlace secundario permite abrir el visor de árbol remoto (`_showIntegratedExplorerModal`) en caso de necesitar inspeccionar identificadores crudos de Drive o hashes MD5 sin salir de la aplicación.

---

## 15. Diario de Cambios en Backups (`BackupJournalManager`) y Límite `inotify`

### 15.1 Aceleración de Incrementales sin Recorrer el Disco
- Cuando un plan de backup activa **Diario de cambios (Journal)** (`enableJournal: true`), `BackupJournalManager` ([app/lib/backup/backup_journal.dart](../app/lib/backup/backup_journal.dart)) engancha vigilancia `inotify` (`Directory.watch(recursive: false)`) sobre cada carpeta recorrida durante el escaneo base.
- Las copias incrementales posteriores aplican únicamente el delta de rutas tocadas (`dirtyPaths`, `dirtyDirs`, `deletedPaths`), evitando recorrer cientos de miles de archivos en disco.
- Si además se activa `journalPersistAcrossRestarts`, el estado del diario se persiste en `~/.local/share/cucudrive/backups_journals/<planId>.json` para restaurar los watches tras reiniciar el PC.

### 15.2 Presupuesto Seguro y Comportamiento ante el Límite `fs.inotify.max_user_watches`
- En Linux, `inotify` consume **1 watch por subcarpeta** (no por archivo). Ubuntu suele configurarlo por defecto en `65.536`.
- `BackupJournalManager` lee `/proc/sys/fs/inotify/max_user_watches` al arrancar y reserva `2.048` watches para el resto del escritorio (`safeWatchBudget = max_user_watches - 2048`).
- Si un plan contiene más subcarpetas que `safeWatchBudget` (o si el kernel devuelve `ENOSPC`/`EMFILE`):
  1. El diario del plan se marca automáticamente como `invalidated` (`watchLimitReached = true`) y libera sus suscripciones para no agotar `inotify` en el escritorio.
  2. La copia continúa y finaliza con normalidad mediante **escaneo incremental estándar**.
  3. Se registra el conteo real de carpetas en `cucudrive.log` (`[BACKUP JOURNAL]`) y la tarjeta del plan muestra un aviso leve (`Diario: límite inotify`) con acceso a las dos soluciones recomendadas:
     - **Opción recomendada:** excluir subcarpetas masivas de caché/metadatos o separarlas en un plan independiente sin Journal.
     - **Opción avanzada:** ampliar `fs.inotify.max_user_watches` vía `/etc/sysctl.d/99-cucudrive-inotify.conf` (`sudo sysctl --system`) y reiniciar completamente CucuDrive (teniendo en cuenta el consumo adicional de RAM del kernel, ~1 KB por carpeta vigilada).



