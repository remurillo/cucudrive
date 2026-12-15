# CucuDrive (Linux & Android)

Cliente de sincronización inteligente de **Google Drive** para **Linux (escritorio GTK: Ubuntu / Debian / Fedora)** y **Android**, **sin dependencias externas ni servidores intermedios** (usa directamente la API v3 de Google Drive por HTTPS en streaming).

> **Documentación técnica:** Consulta [../docs/ARQUITECTURA.md](../docs/ARQUITECTURA.md) para entender la arquitectura interna, flujo de sincronización, canales nativos y formato de archivos de estado.
>
> **Guía de configuración OAuth (`client_id` propio):** Consulta [../docs/GUIA-GOOGLE-CLOUD-OAUTH.md](../docs/GUIA-GOOGLE-CLOUD-OAUTH.md) para obtener tus credenciales gratuitas de Google Drive API paso a paso y pasar tu app a producción evitando la caducidad cada 7 días.

---

## Características principales

1. **Deduplicación inteligente por Hash MD5 (Ahorro de tiempo y datos):**
   - Calcula el hash `MD5` local en streaming y lo compara con `md5Checksum` de Google Drive API v3.
   - Si los hashes coinciden, **vincula el fichero al instante sin volver a subirlo ni descargarlo**.
   - **Caché MD5 persistente:** Al arrancar reutiliza los hashes MD5 guardados en `sync_index.json` si el tamaño y `mtime` del fichero no han cambiado, logrando un arranque instantáneo incluso con miles de archivos.
2. **Vinculación entre dispositivos sin navegador (`CUCU1:...` / `.json`):**
   - Permite exportar una **clave de sesión (`CUCU1:...`)** o un archivo `cucudrive-sesion.json` desde un PC ya conectado e importarlo en un móvil Android u otro PC.
   - Ideal para vincular el móvil o PC de un familiar a tu cuenta de Google Drive **sin tener que iniciar sesión con tu cuenta de Gmail en su navegador ni añadir tu cuenta al sistema Android del teléfono**.
3. **Vigilancia en tiempo real recursiva (`inotify`) y Sondeo inteligente adaptativo:**
   - En Ubuntu vigila `~/CucuDrive` y **todas sus subcarpetas anidadas** en tiempo real mediante `_RecursiveDirectoryWatcher`.
   - **Soporte nativo para guardados atómicos y `rsync`:** Detecta eventos `rename` procedentes de editores (KeePassXC, LibreOffice, Gedit) y herramientas de sincronización (`rsync`), capturando el archivo de destino final al instante aunque el origen use temporales ocultos (`.<archivo>.XXXXXX`).
   - Consulta incremental silenciosa mediante `changes.list` con **sondeo adaptativo**: 10 s tras actividad reciente y 15 s en reposo normal. Cero avisos ni parpadeos si no hay archivos que transferir.
4. **Reconciliación y subida incremental ultrarrápida (<1,5 segundos):**
   - **Subida incremental directa:** Cuando modificas o sincronizas archivos con `rsync`, CucuDrive los sube de inmediato a Google Drive en streaming (`PATCH`) sin necesidad de consultar las 59 páginas de la API de Drive (~68 s de ahorro por ciclo).
   - **Protección contra sobrescrituras y versiones antiguas:** Si Google Drive emite un evento de cambio rezagado para un archivo que acabas de modificar localmente, CucuDrive comprueba marcas de tiempo (`isAfter`) y hashes MD5 para no descargar nunca versiones antiguas sobre tu trabajo reciente.
5. **Modo Android (Subida automática de Cámara + Explorador bajo demanda):**
   - Sube automáticamente las fotos/vídeos de `/storage/emulated/0/DCIM/Camera` a la subcarpeta `CucuDrive/Subidas automáticas` (con opción **Solo con Wi-Fi** y sincronización con `MediaStore`).
   - **Historial persistente de cámara:** Si eliminas o mueves fotos en Drive para organizarlas, el móvil no las vuelve a subir.
   - Incluye **visor táctil de fotos y vídeos a pantalla completa** con zoom interactivo y descarga bajo demanda.
6. **Integración nativa con Ubuntu y Bandeja del Sistema (Tray):**
   - Icono dinámico en la bandeja del sistema (verde para «Al día», azul/animado durante sincronizaciones) con menú contextual (*Abrir*, *Sincronizar ahora*, *Pausar*, *Salir completamente*).
   - Barra de título GTK adaptada al tema activo (`CucuMail`, `Azul noche`, `Claro`, `Noche`, `Automático`).
   - Opción de **minimizar a la bandeja** al cerrar la ventana (`delete-event` interceptado en GTK) y arranque automático con la sesión (`~/.config/autostart/cucudrive.desktop`).
7. **Control de integridad criptográfica y Resumable Uploads:**
   - Subidas en streaming directo con el protocolo oficial **Google Drive Resumable Upload API** (soporte para archivos gigantescos sin saturar la RAM).
   - Control de integridad por tamaño y comprobación cruzada de hash MD5 tras cada descarga antes de dar por válido un archivo.
8. **Recuperación ante cortes y protección contra resurrección de borrados:**
   - Guarda `sync_index.json` tras cada archivo completado.
   - Si la aplicación se cierra a mitad de un fichero dejando un stub de `0 bytes` en Drive, en el siguiente arranque lo detecta y sobrescribe limpiamente sin generar falsos conflictos.
   - Caché de lápidas de 10 min (`_recentlyDeletedPaths`) que impide que la latencia de propagación de Google Drive vuelva a recrear archivos o carpetas que acabas de borrar.
9. **Escudo de Seguridad contra borrado masivo (Circuit Breaker) con visor interactivo:**
   - Si detecta que se van a eliminar más de 20 elementos o más del 10% del total indexado, **bloquea automáticamente el borrado en la nube** para protegerte contra accidentes (ej. `rm -rf`, desconexión de disco o borrado involuntario).
   - **Evaluación independiente de archivos y carpetas:** El borrado de carpetas vacías (ej. tras compilar o archivar proyectos) no bloquea el borrado individual de archivos o fotos sueltas.
   - **Tarjeta interactiva y visor detallado:** Muestra un resumen de las carpetas más afectadas en la pantalla principal y un botón de inspección con **buscador en tiempo real**, filtros por tipo y botones para **[Eliminar en Google Drive]** o **[Restaurar en este equipo]** con 1 clic.
10. **Gestión de historial y comprobación silenciosa en reposo:**
   - Botón en la pestaña Actividad para limpiar el registro de eventos cuando el usuario lo desee.
   - Las comprobaciones periódicas en segundo plano son 100% silenciosas, sin parpadeos ni falsos mensajes de «Indexando» mientras los archivos no hayan sufrido cambios.
11. **Sincronización selectiva (Carpetas omitidas):**
   - Permite omitir carpetas principales de CucuDrive (por ejemplo, `Backup`, copias pesadas o descargas) para que no se descarguen ni sincronicen en equipos secundarios.
   - Se gestionan fácilmente desde la pantalla de Ajustes, con detección automática de carpetas existentes en Google Drive y en disco local.
   - Protección bidireccional estricta: las carpetas excluidas permanecen 100% intactas en Google Drive y en tus otros ordenadores, sin descargas locales ni borrados accidentales en la nube.
12. **Backups versionados (Incremental Eterno + Diario `Journal`):**
   - Copias cifradas opcionalmente con `AES-256-GCM`, deduplicación por contenido (`FastCDC + SHA-256`), compresión inteligente y retención por ciclo de vida Activo/Inactivo.
   - **Diario de cambios (`Journal`):** acelera los incrementales en Linux mediante `inotify` (1 watch por subcarpeta). Si un plan supera el límite `fs.inotify.max_user_watches` del kernel (por defecto `65.536` en Ubuntu, reservando `2.048` para el sistema), CucuDrive pasa automáticamente a escaneo incremental estándar y muestra un aviso leve en la tarjeta del plan explicando cómo excluir/separar carpetas masivas o ampliar el límite con `sysctl`.

---

## Compilación y empaquetado

Requisitos: Flutter SDK en `~/flutter/bin/flutter` (y Android SDK en `~/Android/Sdk` para el APK).

### 1. Generar paquetes para Linux (`.deb` y `.rpm`)
```bash
./packaging/build-deb.sh     # Ubuntu / Debian (amd64)
./packaging/build-rpm.sh     # Fedora (x86_64)
```
Genera los instaladores en `dist/` y en la raíz del repositorio (`../cucu-drive-public_<versión>_amd64.deb` / `.rpm`).

Para instalar o actualizar en Ubuntu / Debian:
```bash
killall cucu_drive || true
sudo apt install ../cucu-drive-public_<versión>_amd64.deb
```

### 2. Generar paquete para Android (`.apk` / `.aab`)
```bash
./packaging/build-apk.sh     # Android ARM64 (distribución directa)
./packaging/build-aab.sh     # Android App Bundle (flavor play)
```
Genera el instalador en `dist/` y en la raíz del repositorio (`../cucu-drive-public_<versión>.apk`).

### Publicar una versión (actualización automática)
Subir `version` en `pubspec.yaml` y ejecutar desde `app/`:
```bash
./packaging/publish.sh deb "Qué hay de nuevo"    # o rpm, apk, tv, todo
```
Las apps instaladas la ven al abrirse, cada 6 horas o con Ajustes → Actualizaciones → Buscar ahora (se puede desactivar ahí).

### 3. Ejecutar tests y análisis estático
```bash
flutter analyze
flutter test
```
