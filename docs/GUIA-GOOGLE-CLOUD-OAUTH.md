# Configuración de Google Drive API (Obtener tu propio `client_id`)

Para evitar límites de cuota compartidos y garantizar la privacidad de tus datos, la edición pública de **CucuDrive** utiliza tus propias credenciales gratuitas de Google Cloud. El proceso toma **menos de 5 minutos** y **no requiere tarjeta de crédito**.

> **Nota:** CucuDrive no proporciona almacenamiento. Utiliza tu propia cuenta de Google Drive para sincronizar y guardar tus copias de seguridad.

---

## Paso 1: Crear un proyecto en Google Cloud

1. Accede a [Google Cloud Console](https://console.cloud.google.com) e inicia sesión con tu cuenta de Google.
2. Haz clic en el selector de proyectos en la barra superior izquierda y selecciona **Proyecto nuevo**.
3. Asigna un nombre al proyecto (por ejemplo, `Drive-Sync-Personal`) y haz clic en **Crear**.
4. Asegúrate de que el nuevo proyecto esté seleccionado en la barra superior.

---

## Paso 2: Habilitar la API de Google Drive

1. Abre el menú lateral izquierdo (`☰`) y ve a **APIs y servicios > Biblioteca**.
2. Busca **Google Drive API**, haz clic sobre el resultado y pulsa **Habilitar**.

---

## Paso 3: Configurar la pantalla de consentimiento

1. En el menú lateral, ve a **APIs y servicios > Pantalla de consentimiento de OAuth > Público > Comenzar**.
2. Selecciona **Externo** (**Usuarios externos**) como tipo de usuario.
3. Completa únicamente los campos obligatorios:
   - **Nombre de la aplicación:** el nombre que prefieras (por ejemplo, `Mi Drive Personal`).
   - **Correo electrónico de asistencia al usuario:** tu dirección de Gmail.
   - **Información de contacto del desarrollador:** tu dirección de Gmail.
4. Pulsa **Guardar y continuar** hasta finalizar el asistente y haz clic en **Crear**.

---

## Paso 4: Añadir tu correo como usuario de prueba

> ⚠️ **Importante:** Mientras la aplicación esté en modo de prueba personal, Google bloqueará el inicio de sesión si no agregas tu cuenta a la lista permitida.

1. Dentro de **Pantalla de consentimiento de OAuth > Público**, busca el apartado **Usuarios de prueba**.
2. Haz clic en **+ ADD USERS** (*Añadir usuarios*).
3. Introduce tu correo electrónico de Google y haz clic en **Guardar**.

---

## Paso 5: Generar las credenciales (`client_id` y `client_secret`)

1. En el menú lateral, ve a **APIs y servicios > Credenciales** *(o **Google Auth Platform > Clientes**)*.
2. Haz clic en **+ CREAR CREDENCIALES** en la parte superior y selecciona **ID de cliente de OAuth**.
3. En **Tipo de aplicación**, elige **App de escritorio** (*Desktop app*).
4. Asigna un nombre (por ejemplo, `Cliente Local`) y pulsa **Crear**.
5. Descarga el archivo JSON e impórtalo en **Cuenta Drive → Importar `credentials.json`** (o copia manualmente tu **ID de cliente** `client_id` y tu **Secreto de cliente** `client_secret`).

---

## Notas sobre el inicio de sesión

- **Advertencia de seguridad de Google:** Al iniciar sesión por primera vez, Google mostrará una pantalla indicando que *«Google no ha verificado esta aplicación»*. Esto es completamente normal porque acabas de crear tu propio proyecto personal. Haz clic en **Configuración avanzada** y luego en **Ir a [Nombre de tu app] (no seguro)** para autorizar el acceso.
- **Caducidad del token en modo prueba:** Mientras tu proyecto de Google Cloud permanezca en estado *«En prueba»*, los tokens de autorización caducan cada **7 días**, por lo que tendrás que volver a iniciar sesión semanalmente. Para evitarlo, sigue el paso opcional a continuación.

---

## Pasar la aplicación a producción (evitar que la sesión caduque cada 7 días)

Si quieres que tu sesión se mantenga activa de forma continua sin volver a iniciar sesión cada semana:

1. En el menú lateral izquierdo, ve a **APIs y servicios > Información de la marca** (*Branding*).
2. Rellena el **Nombre de la aplicación** y el **Correo electrónico de asistencia al usuario**.
3. Completa los campos de dominio con tu propia web o un dominio válido:
   - **Página principal de la aplicación:** `https://tudominio.com`
   - **Vínculo de la política de privacidad de la aplicación:** `https://tudominio.com/privacidad`
   - **Dominios autorizados:** `tudominio.com`
   - **Información de contacto del desarrollador:** tu dirección de correo.
4. Pulsa **Guardar**.
5. Regresa a **Público** y haz clic en **Publicar aplicación**.
