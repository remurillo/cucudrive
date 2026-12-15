# CucuDrive TV (Android TV & Linux)

Visor de fotos, vídeos y presentaciones en salón para **Google Drive**, diseñado para navegar con mando a distancia (D-Pad), con bloqueo por PIN y emparejamiento rápido desde **CucuDrive** sin escribir contraseñas en el televisor.

> Consulta el [README principal](../README.md) y la [Guía de Google Cloud OAuth](../docs/GUIA-GOOGLE-CLOUD-OAUTH.md).

## Características principales

* **Navegación nativa con mando (D-Pad):** foco visual claro para Android TV y pantallas grandes.
* **Galería y presentaciones:** visualización fluida de fotos y vídeos desde Google Drive directamente por HTTPS.
* **Emparejamiento sin teclado:** vinculación rápida por Wi-Fi local (`CUCUPAIR:`) o código de sesión (`CUCU1:...`) desde CucuDrive en móvil o PC.
* **Control con PIN:** protege el acceso o ajustes en el salón.

## Compilación y tests

Desde esta carpeta (`tv/`):

```bash
flutter analyze
flutter test
./packaging/build-tv-apk.sh   # Genera dist/cucu-drive-tv_<versión>_android-tv.apk
```

## Licencia

Distribuido bajo licencia **GNU GPLv3 (`GPL-3.0-only`)**. Consulta [LICENSE](../LICENSE).
