# Recuperación de emergencia 100 % Offline (sin Google Drive API)

Uno de los principios fundamentales de **CucuDrive** es que **tus datos cifrados jamás quedan atrapados**: no dependes de servidores intermedios ni de que la API de Google Drive esté disponible para siempre.

Tanto la **Bóveda cifrada** (`CucuDrive Bóveda`) como los **Backups versionados AES-256** (`CucuDrive Backups`) utilizan formatos **100 % abiertos (GNU GPLv3)**, autocontenidos y basados en criptografía estándar (`PBKDF2-HMAC-SHA256` + `AES-256-GCM`).

---

## Cómo recuperar tus datos si Google Drive API no está disponible

### Paso 1 — Descarga tus carpetas manualmente
Puedes obtener tus archivos cifrados en cualquier momento sin usar la API de Google Drive:
- Desde **[drive.google.com](https://drive.google.com)**: clic derecho sobre `CucuDrive Bóveda`, `CucuDrive Backups` (o solo la carpeta `plan_...` del backup que quieras recuperar) → **Descargar**, y descomprime el `.zip`.
- O desde **[Google Takeout](https://takeout.google.com)**: el servicio oficial y gratuito de Google para exportar una copia completa de tus datos en `.zip` (amparado por el derecho de portabilidad de datos, sin depender de APIs de terceros). En *takeout.google.com* puedes desmarcar el resto de servicios, elegir solo **Drive** (e incluso seleccionar únicamente `CucuDrive Bóveda` o `CucuDrive Backups`) y descargar tus carpetas cómodamente aunque ocupen decenas de GB.
- **Descargas grandes divididas en varios ZIP (`-001`, `-002`, …):** cuando una carpeta supera ~2 GB, Google Drive la divide en varias partes. No necesitas mezclarlas a mano: descomprime todas las partes dentro de la misma carpeta padre y selecciona esa carpeta en CucuDrive; el asistente unificará automáticamente `plan.json`, `catalog.json.gz`, `snapshots/`, `packs/` y los archivos `.cv` de todas las partes.

### Paso 2 — Abre CucuDrive (no necesitas conectar ninguna cuenta)
No hace falta configurar OAuth ni iniciar sesión en Google Drive:
- **Para la Bóveda cifrada:** abre la pestaña **Bóveda** (o la pestaña **Ayuda**) y pulsa **«Recuperar offline (sin Google API)»**.
  1. Selecciona la carpeta descargada (puede ser directamente `CucuDrive Bóveda` o la raíz descomprimida de Google Takeout; CucuDrive localiza `cucuvault.json` automáticamente).
  2. Introduce tu **contraseña** o tu **clave de recuperación** de 32 caracteres.
  3. Elige la carpeta de destino y pulsa **Descifrar offline**. Todos los nombres y archivos se descifran en streaming verificando cada bloque `AES-256-GCM`.

- **Para Backups cifrados (o sin cifrar):** abre la pestaña **Backups** (o la pestaña **Ayuda**) y pulsa **«Recuperar offline (Takeout)»**.
  1. Selecciona la carpeta descargada (`CucuDrive Backups`, la carpeta de un plan concreto o la raíz descomprimida de Google Takeout).
  2. CucuDrive detecta automáticamente todos los planes (`plan.json` + `catalog.json.gz`), los puntos temporales (`snapshots/*.snap`) y los contenedores (`packs/*.cucupack`).
  3. Elige el plan y la fecha a restaurar, introduce tu contraseña si el plan tiene cifrado `AES-256`, elige el destino y pulsa **Restaurar offline**. Cada bloque restaurado se verifica con **SHA-256**.

---

## Especificación abierta de los formatos

### 1. Bóveda cifrada (`CucuDrive Bóveda`)
- **`cucuvault.json`**: manifiesto público en JSON con versión, KDF (`pbkdf2-hmac-sha256`, 200 000 iteraciones), tamaño de bloque (4 MiB), sales y la *Master Key* de 64 bytes (32 B para contenido + 32 B para nombres) envuelta con `AES-256-GCM` por la contraseña y por la clave de recuperación.
- **Nombres (`.cv`)**: cifrado SIV determinista autenticado con `HMAC-SHA256` + `AES-256-GCM` sobre la subclave de nombres.
- **Contenido**: cabecera autenticada + bloques secuenciales de 4 MiB cifrados con `AES-256-GCM` (nonce derivado por bloque e índice).
- Implementación de referencia: [`app/lib/vault/vault_crypto.dart`](../app/lib/vault/vault_crypto.dart) y [`app/lib/offline_recovery.dart`](../app/lib/offline_recovery.dart).

### 2. Backups versionados (`CucuDrive Backups/<equipo>/<planId>/`)
- **`plan.json`**: metadatos del plan, sal Base64 (`encryptionSaltBase64`) y verificador cifrado (`encryptionVerifierBase64`) si tiene cifrado `AES-256`.
- **`catalog.json.gz`**: catálogo gzip en JSON con el índice de bloques (`chunkIndex`: SHA-256 → `packId`, `offset`, `storedSize`, `compressed`, `encrypted`), lista de `packs` y resumen de `snapshots`.
- **`snapshots/<id>.snap`**: JSON comprimido con gzip (y cifrado con `AES-256-GCM` si el plan está cifrado) que describe todos los archivos, carpetas y secuencia de hashes SHA-256 de cada archivo.
- **`packs/<packId>.cucupack`**: contenedor binario con cabecera mágica de 8 bytes `CUCUPCK1` seguida de bloques concatenados. Cada bloque cifrado usa formato `[12 B nonce][ciphertext][16 B MAC]` con clave derivada por `PBKDF2-HMAC-SHA256` (100 000 iteraciones, 256 bits).
- Implementación de referencia: [`app/lib/backup/backup_crypto.dart`](../app/lib/backup/backup_crypto.dart), [`app/lib/backup/pack_store.dart`](../app/lib/backup/pack_store.dart) y [`app/lib/offline_recovery.dart`](../app/lib/offline_recovery.dart).
