<p align="center">
  <img src="tv/assets/icon.png" alt="CucuDrive" width="84" />
</p>

<h1 align="center">CucuDrive</h1>

<p align="center">
  <strong>Cliente Open Source de sincronización, bóveda cifrada, backups y galería TV para Google Drive</strong><br />
  <em>Linux (Ubuntu / Debian / Fedora), Android y Android TV — directo contra Google Drive API v3, sin servidores intermedios.</em>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GNU%20GPLv3-10b981.svg" alt="Licencia: GNU GPLv3" /></a>
  <a href="https://cucudrive.com"><img src="https://img.shields.io/badge/Web-cucudrive.com-38bdf8.svg" alt="Web oficial" /></a>
  <img src="https://img.shields.io/badge/Flutter-Linux%20%7C%20Android%20%7C%20Android%20TV-02569B.svg" alt="Flutter: Linux, Android, Android TV" />
  <a href="https://github.com/remurillo/cucudrive/actions/workflows/ci-compatibility.yml"><img src="https://github.com/remurillo/cucudrive/actions/workflows/ci-compatibility.yml/badge.svg" alt="CI & Linux Compatibility" /></a>
</p>

<p align="center">
  <strong><a href="#capturas-de-pantalla--screenshots">Capturas / Screenshots</a></strong> · <strong><a href="#español">Español</a></strong> · <strong><a href="#english">English</a></strong>
</p>

---

## Capturas de pantalla / Screenshots

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/sync-desktop.png" alt="Sincronización en Linux" /><br />
      <sub><strong>Sincronización / Sync</strong> — Linux (inotify + MD5 + CucuDriveCloud)</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/vault-desktop.png" alt="Bóveda cifrada zero-knowledge" /><br />
      <sub><strong>Bóveda cifrada / Encrypted Vault</strong> — Zero-knowledge AES-256-GCM</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/backups-desktop.png" alt="Backups versionados AES-256 y SFTP" /><br />
      <sub><strong>Backups</strong> — Incrementales FastCDC, AES-256 y SFTP/SSH</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/activity-desktop.png" alt="Actividad unificada" /><br />
      <sub><strong>Actividad / Activity</strong> — Cronología unificada (Sync, Bóveda y Backups)</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/tv-home.png" alt="CucuDrive en Android TV" /><br />
      <sub><strong>CucuDrive TV</strong> — Android TV / Google TV con control remoto y PIN</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/mobile-compact.png" alt="CucuDrive en Android" width="210" /><br />
      <sub><strong>Android</strong> — Subida automática de fotos/vídeos y Bóveda bajo demanda</sub>
    </td>
  </tr>
</table>

---

## Español

**CucuDrive** es software libre (**GNU GPLv3 · `GPL-3.0-only`**) escrito en **Flutter / Dart** para sincronizar, respaldar y disfrutar tus archivos, fotos y vídeos en **Google Drive** directamente desde tus dispositivos, sin intermediarios ni cuotas de terceros.

Este repositorio incluye las dos aplicaciones oficiales del proyecto:

| Carpeta | Aplicación | Plataformas | Versión |
| :--- | :--- | :--- | :--- |
| [`app/`](app/) | **CucuDrive** — Sincronización inteligente, bóveda cifrada, cámara y backups | Linux (`.deb` / `.rpm`) y Android (`.apk` / `.aab`) | `1.6.8` |
| [`tv/`](tv/) | **CucuDrive TV** — Visor de fotos, vídeos y presentaciones en salón con PIN | Android TV (`.apk`) y Linux | `1.1.4` |

### Características principales

* **Deduplicación inteligente por MD5 y caché local:** evita subidas y descargas duplicadas comparando hashes en streaming contra Google Drive API v3.
* **Bóveda cifrada zero-knowledge (`AES-256-GCM`):** cifra en tu dispositivo tanto los nombres como el contenido de tus archivos; úsala como unidad virtual en Nautilus (0 B en claro al bloquear), carpeta local sincronizada o bajo demanda en Android.
* **Vigilancia en tiempo real (`inotify`) en Linux:** soporte nativo para guardados atómicos (KeePassXC, LibreOffice, `rsync`), integración con la bandeja del sistema (Tray) y extensión opcional de insignias para GNOME Files / Nautilus (`GPL-2.0-or-later`).
* **Backups versionados incrementales:** cifrado opcional `AES-256-GCM`, deduplicación por contenido (`FastCDC + SHA-256`), origen local o SFTP, y retención inteligente.
* **Escudo contra borrado masivo (Circuit Breaker):** bloquea automáticamente borrados masivos accidentales en la nube y permite inspeccionar, confirmar o restaurar archivos en 1 clic.
* **Sincronización selectiva y modo Android:** carpetas omitidas bidireccionales, subida automática de cámara (solo Wi-Fi opcional) con historial persistente y visor multimedia táctil.
* **Vinculación rápida entre dispositivos:** códigos de sesión `CUCU1:...` y emparejamiento local `CUCUPAIR:` por Wi-Fi para **CucuDrive TV** sin escribir contraseñas con el mando del televisor.
* **OAuth propio del usuario:** sin credenciales incrustadas ni servidores intermedios — consulta la [Guía de Google Cloud OAuth](docs/GUIA-GOOGLE-CLOUD-OAUTH.md).

### Compilación rápida

Requisitos: **Flutter SDK** (y **Android SDK** para `.apk` / `.aab`).

```bash
# CucuDrive (Linux / Android)
cd app
flutter test
./packaging/build-deb.sh     # Paquete .deb (Debian / Ubuntu)
./packaging/build-rpm.sh     # Paquete .rpm (Fedora)
./packaging/build-apk.sh     # Paquete .apk (Android ARM64)
./packaging/build-aab.sh     # Paquete .aab (Google Play)

# CucuDrive TV (Android TV)
cd ../tv
flutter test
./packaging/build-tv-apk.sh  # Paquete .apk (Android TV)
```

### Documentación

* **[README de CucuDrive](app/README.md)** — características completas y flujo de compilación.
* **[README de CucuDrive TV](tv/README.md)** — compilación y características de la app para televisor.
* **[Arquitectura interna](docs/ARQUITECTURA.md)** — motor de sincronización, canales nativos y formatos de estado.
* **[Guía de Google Cloud OAuth](docs/GUIA-GOOGLE-CLOUD-OAUTH.md)** — cómo crear tus credenciales gratuitas de Google Drive API.
* **[Recuperación 100 % Offline (sin Google API)](docs/RECUPERACION-OFFLINE.md)** — cómo descifrar tu Bóveda y restaurar Backups AES-256 desde Google Takeout o una descarga manual, más la especificación abierta de los formatos.

### Licencia

**CucuDrive** y **CucuDrive TV** son software libre distribuidos bajo la licencia **GNU General Public License v3.0 (`GPL-3.0-only`)**.

* Copyright © 2026 **Robert Eduardo Murillo Orellana**
* Texto completo de la licencia: [LICENSE](LICENSE)
* Extensión opcional de Nautilus (`cucudrive-nautilus.py`): `GPL-2.0-or-later`
* Web oficial: [https://cucudrive.com](https://cucudrive.com)

---

## English

**CucuDrive** is **Free & Open Source software (`GPL-3.0-only`)** built with **Flutter / Dart** to sync, back up, and browse your **Google Drive** files, photos, and videos directly from your own devices — talking straight to Google Drive API v3 with no middleman servers.

This repository contains both official apps:

| Directory | Application | Platforms | Version |
| :--- | :--- | :--- | :--- |
| [`app/`](app/) | **CucuDrive** — Smart sync, encrypted vault, camera & backups | Linux (`.deb` / `.rpm`) & Android (`.apk` / `.aab`) | `1.6.8` |
| [`tv/`](tv/) | **CucuDrive TV** — Living-room photo/video gallery & slideshows with PIN lock | Android TV (`.apk`) & Linux | `1.1.4` |

### Key Features

* **Smart MD5 Deduplication & Persistent Cache:** Streams MD5 hashes against Google Drive API v3 to link identical files instantly without re-uploading or re-downloading.
* **Zero-Knowledge Encrypted Vault (`AES-256-GCM`):** Encrypts both filenames and file contents locally before upload; use it as a virtual drive in Nautilus (zero plaintext on disk when locked), a synced local folder, or on demand on Android.
* **Real-Time Linux Watching (`inotify`):** Native support for atomic saves (KeePassXC, LibreOffice, `rsync`), system tray integration, and an optional GNOME Files / Nautilus emblem extension (`GPL-2.0-or-later`).
* **Encrypted Versioned Backups:** Optional `AES-256-GCM` encryption, content-defined chunking deduplication (`FastCDC + SHA-256`), local or SFTP sources, and configurable retention.
* **Mass-Deletion Circuit Breaker:** Automatically blocks accidental bulk cloud deletions and provides an interactive diff viewer to inspect, confirm, or restore files in 1 click.
* **Selective Sync & Android Camera Upload:** Exclude top-level folders safely on secondary devices, auto-upload camera photos/videos (optional Wi-Fi only) with persistent history, and browse media on demand.
* **Easy Device Pairing:** Browserless session codes (`CUCU1:...`) and LAN pairing (`CUCUPAIR:`) for **CucuDrive TV** without typing passwords on a TV remote.
* **Bring Your Own OAuth Credentials:** Zero embedded secrets and zero cloud middlemen — see the [Google Cloud OAuth Guide](docs/GUIA-GOOGLE-CLOUD-OAUTH.md).

### Quick Build

Requirements: **Flutter SDK** (plus **Android SDK** for `.apk` / `.aab`).

```bash
# CucuDrive (Linux / Android)
cd app
flutter test
./packaging/build-deb.sh     # .deb package (Debian / Ubuntu)
./packaging/build-rpm.sh     # .rpm package (Fedora)
./packaging/build-apk.sh     # .apk package (Android ARM64)
./packaging/build-aab.sh     # .aab bundle (Google Play)

# CucuDrive TV (Android TV)
cd ../tv
flutter test
./packaging/build-tv-apk.sh  # .apk package (Android TV)
```

### License

**CucuDrive** and **CucuDrive TV** are free software licensed under the **GNU General Public License v3.0 (`GPL-3.0-only`)**.

* Copyright © 2026 **Robert Eduardo Murillo Orellana**
* Full license text: [LICENSE](LICENSE)
* Optional Nautilus extension (`cucudrive-nautilus.py`): `GPL-2.0-or-later`
* Official website: [https://cucudrive.com](https://cucudrive.com)
