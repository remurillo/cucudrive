import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../i18n.dart';
import '../models.dart';
import '../theme.dart';
import 'offline_recovery_dialogs.dart';

/// Modelo de un tema de ayuda y funciones de CucuDrive.
class _HelpTopic {
  const _HelpTopic({
    required this.title,
    required this.icon,
    required this.category,
    required this.summary,
    required this.details,
    this.badge,
    this.keywords = const [],
  });

  final String title;
  final IconData icon;
  final String category;
  final String summary;
  final List<String> details;
  final String? badge;
  final List<String> keywords;

  bool matches(String query) {
    if (query.trim().isEmpty) return true;
    final q = query.toLowerCase().trim();
    if (title.toLowerCase().contains(q)) return true;
    if (category.toLowerCase().contains(q)) return true;
    if (summary.toLowerCase().contains(q)) return true;
    if (badge != null && badge!.toLowerCase().contains(q)) return true;
    if (keywords.any((k) => k.toLowerCase().contains(q))) return true;
    return details.any((d) => d.toLowerCase().contains(q));
  }
}

/// Pantalla integrada de Ayuda y Guía de Funciones de CucuDrive.
/// Puede usarse integrada como pestaña en el cuerpo principal de la aplicación
/// o mostrarse como vista modal.
class HelpScreen extends StatefulWidget {
  const HelpScreen({
    super.key,
    this.isWide = false,
    this.embedded = true,
    this.isAndroidOverride,
  });

  final bool isWide;
  final bool embedded;
  final bool? isAndroidOverride;

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  String? _selectedCategory;

  bool get _isAndroid => widget.isAndroidOverride ?? Platform.isAndroid;

  static const List<_HelpTopic> _androidTopics = [
    _HelpTopic(
      title: '¿Cómo funciona CucuDrive en Android?',
      icon: Icons.phone_android_rounded,
      category: 'General',
      badge: 'Móvil',
      keywords: ['android', 'google drive', 'subidas', 'nube', 'espacio', 'solo subida'],
      summary:
          'Copia automática de tu cámara a Google Drive y explorador completo de tu nube bajo demanda.',
      details: [
        'CucuDrive no proporciona almacenamiento. Utiliza tu propia cuenta de Google Drive para sincronizar y guardar tus copias de seguridad.',
        'A diferencia de la versión de ordenador (que sincroniza todos los archivos en disco), en Android CucuDrive trabaja en modo inteligente de solo subida para no llenar la memoria de tu teléfono.',
        'Sube automáticamente tus fotos y vídeos nuevos de la cámara hacia la carpeta CucuDrive/Subidas automáticas en Google Drive.',
        'Si borras fotos o vídeos del teléfono para liberar espacio, permanecerán guardados y seguros en Google Drive.',
        'Al mismo tiempo puedes explorar todo el árbol de carpetas de CucuDrive en la nube y abrir o descargar cualquier archivo solo cuando lo necesites.',
      ],
    ),
    _HelpTopic(
      title: 'Subidas Automáticas de Cámara y Anti-resubida',
      icon: Icons.photo_camera_back_rounded,
      category: 'Cámara',
      badge: 'Automático',
      keywords: ['camara', 'fotos', 'videos', 'dcim', 'galeria', 'capturas', 'resubir', 'md5'],
      summary:
          'Respalda automáticamente fotos y vídeos de DCIM/Camera sin volver a subir lo que ya organizaste en Drive.',
      details: [
        'Por defecto vigila la carpeta de la cámara (/storage/emulated/0/DCIM/Camera), aunque en Ajustes puedes cambiarla fácilmente a Capturas o Pictures.',
        'Carpeta única por móvil: Cada teléfono sube sus fotos y vídeos a su propia subcarpeta dentro de Subidas automáticas/<Nombre del móvil> (sin subcarpetas por fechas), personalizable en Ajustes para diferenciar varios dispositivos.',
        'Control independiente para fotos y vídeos: En Ajustes (y antes de vincular la cuenta) puedes elegir por separado para Fotos y para Vídeos si subir «Todos (existentes y nuevos)», «Solo nuevos a partir de ahora» o «No subir».',
        'Historial anti-resubida: CucuDrive recuerda las fotos y vídeos que ya se subieron. Si después los mueves a álbumes o los borras en Google Drive desde el PC, el móvil no los volverá a subir.',
        'Deduplicación por huella MD5: Antes de transferir un archivo comprueba si ya existe con idéntico contenido en la nube para evitar duplicados y ahorrar datos.',
      ],
    ),
    _HelpTopic(
      title: 'Bóveda Cifrada en el Móvil (Zero-Knowledge)',
      icon: Icons.enhanced_encryption_rounded,
      category: 'Privacidad',
      badge: 'AES-256-GCM',
      keywords: ['boveda', 'cifrado', 'encriptar', 'privacidad', 'clave', 'recuperacion', 'aes'],
      summary:
          'Accede desde tu móvil a la misma Bóveda cifrada que usas en PC, descifrando archivos bajo demanda sin dejar copias en tu galería.',
      details: [
        'Comparte la misma carpeta «CucuDrive Bóveda» con tu PC: los nombres de archivo/carpeta (.cv) y el contenido se cifran y descifran únicamente en tu dispositivo.',
        'Acceso bajo demanda en caché privada: al abrir un documento o foto se descifra en la memoria privada interna de la app (invisible para la Galería) y puedes subir archivos puntuales, crear carpetas o eliminar.',
        'Bloqueo seguro: al pulsar Bloquear o tras el tiempo de inactividad configurado (5/15/30 min), la clave se borra de la memoria y toda la caché temporal descifrada se elimina del teléfono.',
        'Totalmente separada de «Subidas automáticas» para no mezclar tus fotos normales de cámara con tus archivos cifrados.',
      ],
    ),
    _HelpTopic(
      title: 'Explorar Archivos, Visor de Fotos y Subidas Manuales',
      icon: Icons.folder_copy_rounded,
      category: 'Archivos',
      badge: 'Bajo demanda',
      keywords: ['archivos', 'explorar', 'visor', 'fotos', 'zoom', 'descargar', 'crear carpeta', 'subir'],
      summary:
          'Navega por toda tu nube de CucuDrive, visualiza fotos a pantalla completa y sube ficheros sueltos.',
      details: [
        'Desde la pestaña Archivos puedes entrar en cualquier carpeta de CucuDrive en Google Drive y deslizar hacia abajo para refrescar el contenido.',
        'Visor interactivo de fotos: Toca cualquier imagen para verla a pantalla completa con zoom, deslizar entre fotos de la misma carpeta o guardarla en el dispositivo.',
        'Subir archivos y crear carpetas: Usa los iconos de la barra de ruta superior para crear carpetas nuevas o subir documentos sueltos directamente desde el móvil.',
        'Toca cualquier archivo no gráfico para inspeccionar sus detalles, descargarlo, abrirlo con otra aplicación o moverlo a la papelera de Drive.',
      ],
    ),
    _HelpTopic(
      title: 'Subidas Reanudables para Vídeos Grandes',
      icon: Icons.replay_rounded,
      category: 'Rendimiento',
      badge: 'Resiliencia',
      keywords: ['videos', 'grandes', 'cortes', 'reanudar', 'bloques', 'wifi', 'memoria'],
      summary:
          'Los vídeos pesados se envían por bloques y se reanudan desde el punto exacto si se corta la conexión.',
      details: [
        'CucuDrive lee los vídeos y archivos grandes por bloques directamente desde el almacenamiento para mantener muy bajo el consumo de memoria RAM.',
        'Si pierdes cobertura, cambias de red Wi-Fi o se interrumpe la app en mitad de una subida, en el siguiente intento continúa desde el último bloque confirmado por Google Drive sin empezar de cero.',
      ],
    ),
    _HelpTopic(
      title: 'Permisos, Batería en Segundo Plano y Solo Wi-Fi',
      icon: Icons.battery_charging_full_rounded,
      category: 'Ajustes',
      badge: 'Recomendado',
      keywords: ['permisos', 'almacenamiento', 'bateria', 'segundo plano', 'wifi', 'datos moviles'],
      summary:
          'Configura los permisos de Android para que tus fotos y vídeos se suban solos sin gastar datos móviles.',
      details: [
        'Acceso a fotos y vídeos: Es imprescindible para que CucuDrive pueda leer DCIM/Camera (o Capturas/Pictures/Movies) y subir automáticamente tus fotos y vídeos nuevos. Puedes activarlo en Ajustes → Permisos y segundo plano en Android.',
        'Sin restricción de batería: Recomendado para evitar que Android detenga las subidas automáticas cuando bloqueas la pantalla.',
        'Solo con Wi-Fi: Activa esta opción en Ajustes si quieres que las fotos y vídeos esperen a estar en una red Wi-Fi antes de subirse.',
      ],
    ),
    _HelpTopic(
      title: 'Vincular tu Cuenta con Código QR o Clave CUCU1',
      icon: Icons.qr_code_scanner_rounded,
      category: 'Conectividad',
      badge: '1-Clic',
      keywords: ['vincular', 'qr', 'cucu1', 'clave', 'sesion', 'pc', 'sin navegador', 'gmail'],
      summary:
          'Conecta el móvil a tu Google Drive escaneando un QR desde tu PC, sin añadir tu Gmail al teléfono.',
      details: [
        'Desde tu PC ya vinculado, abre Cuenta Drive → Mostrar código QR y escanéalo desde el móvil para iniciar sesión al instante.',
        'También puedes usar tu móvil vinculado para autorizar un PC nuevo escaneando el código QR que muestra el ordenador.',
        'Si no tienes ambos dispositivos delante, puedes pegar una clave CUCU1:... o importar un archivo de sesión .json desde la pestaña Cuenta.',
      ],
    ),
    _HelpTopic(
      title: 'Configurar Google Drive API (Obtener tu propio client_id)',
      icon: Icons.vpn_key_outlined,
      category: 'Conectividad',
      badge: 'Guía OAuth',
      keywords: [
        'client_id',
        'client_secret',
        'credentials.json',
        'google cloud',
        'oauth',
        'api',
        '7 dias',
        'produccion',
        'publicar',
        'usuarios de prueba',
      ],
      summary:
          'Pasos vigentes en Google Cloud Console para crear tus credenciales gratuitas y evitar la caducidad de 7 días.',
      details: [
        'Paso 1 (Crear proyecto): Entra en console.cloud.google.com, pulsa el selector de proyectos (arriba a la izquierda) → Proyecto nuevo (ej. Drive-Sync-Personal) → Crear y asegúrate de tenerlo seleccionado.',
        'Paso 2 (Habilitar API): Abre el menú lateral (☰) → APIs y servicios → Biblioteca, busca «Google Drive API» y pulsa Habilitar.',
        'Paso 3 (Pantalla de consentimiento): Ve a APIs y servicios → Pantalla de consentimiento de OAuth → Público → Comenzar. Elige Externo (Usuarios externos), rellena Nombre de la aplicación, Correo de asistencia y Contacto del desarrollador (tu Gmail), pulsa Guardar y continuar hasta finalizar y Crear.',
        'Paso 4 (Usuario de prueba): En Pantalla de consentimiento de OAuth → Público → Usuarios de prueba, pulsa «+ ADD USERS», introduce tu correo de Google y guarda (obligatorio mientras esté en modo prueba).',
        'Paso 5 (Crear credenciales): Ve a APIs y servicios → Credenciales (o Google Auth Platform → Clientes) → + CREAR CREDENCIALES → ID de cliente de OAuth → App de escritorio (Desktop app) → Crear. Descarga el JSON e impórtalo en Cuenta Drive.',
        'Aviso al iniciar sesión: si Google muestra «Google no ha verificado esta aplicación», es normal porque el proyecto es tuyo. Pulsa Configuración avanzada → Ir a [Nombre de tu app] (no seguro).',
        'Pasar a producción (evitar caducidad cada 7 días): Ve a APIs y servicios → Información de la marca. Rellena nombre y correo de asistencia, Página principal: https://tudominio.com, Política de privacidad: https://tudominio.com/privacidad, Dominios autorizados: tudominio.com (usa tu propio dominio o web) y tu correo en contacto del desarrollador. Pulsa Guardar, vuelve a Público y pulsa «Publicar aplicación».',
      ],
    ),
    _HelpTopic(
      title: 'Actualizaciones Seguras y Privacidad',
      icon: Icons.verified_user_rounded,
      category: 'Seguridad',
      badge: 'Firmado',
      keywords: ['actualizaciones', 'apk', 'firma', 'sha256', 'privacidad', 'seguridad'],
      summary:
          'Conexión directa con Google Drive API y verificación criptográfica en cada actualización.',
      details: [
        'CucuDrive se conecta directamente por HTTPS con los servidores oficiales de Google Drive sin pasar tus archivos por servidores de terceros.',
        'Al buscar nuevas versiones en Ajustes, la app comprueba la firma digital Ed25519 y la huella SHA-256 del paquete APK antes de abrir el instalador.',
      ],
    ),
  ];

  static const List<_HelpTopic> _desktopTopics = [
    _HelpTopic(
      title: '¿Qué es CucuDrive y cómo funciona?',
      icon: Icons.cloud_sync_rounded,
      category: 'General',
      badge: 'Nativo',
      keywords: ['arquitectura', 'google drive', 'nativo', 'daemon', 'sincronizacion'],
      summary:
          'Sincronizador inteligente y silencioso de Google Drive para Ubuntu y Android, sin dependencias externas.',
      details: [
        'CucuDrive no proporciona almacenamiento. Utiliza tu propia cuenta de Google Drive para sincronizar, guardar tu Bóveda cifrada y almacenar tus copias de seguridad.',
        'CucuDrive se comunica directamente con la API oficial v3 de Google Drive mediante HTTPS en streaming, sin procesos CLI externos.',
        'En Ubuntu Desktop sincroniza de forma bidireccional tu carpeta personal ~/CucuDrive, ofrece la unidad virtual CucuDriveCloud, una Bóveda cifrada zero-knowledge opcional y Backups versionados.',
        'En Android sube automáticamente tus fotos y vídeos de la cámara (DCIM/Camera) a Subidas automáticas/<Nombre del móvil> y te permite explorar todo el árbol remoto bajo demanda.',
        'Arranque ultrarrápido (< 0.1 s): Carga el índice en memoria y verifica cambios en segundo plano con una sola llamada HTTP (/drive/v3/changes) sin congelar la interfaz.',
      ],
    ),
    _HelpTopic(
      title: 'Unidad Virtual (CucuDriveCloud)',
      icon: Icons.storage_rounded,
      category: 'Sincronización',
      badge: 'Bajo demanda',
      keywords: ['unidad virtual', 'cucudrivecloud', 'webdav', 'nautilus', 'cache', 'espacio'],
      summary:
          'Navega y abre todo tu Google Drive directamente desde Nautilus sin ocupar espacio fijo en tu disco.',
      details: [
        'Activa el interruptor CucuDriveCloud en la pestaña Sincronización para montar Google Drive en Nautilus mediante WebDAV local.',
        'Convive sin conflictos con la sincronización local de ~/CucuDrive, los Backups y la Bóveda cifrada.',
        'Incluye caché local LRU configurable para abrir archivos al instante y botón en 1 clic para vaciar la caché.',
      ],
    ),
    _HelpTopic(
      title: 'Bóveda Cifrada (Zero-Knowledge de nombres y contenidos)',
      icon: Icons.enhanced_encryption_rounded,
      category: 'Seguridad',
      badge: 'AES-256-GCM',
      keywords: [
        'boveda',
        'cifrado',
        'encriptar',
        'zero-knowledge',
        'aes',
        'clave recuperacion',
        'unidad virtual',
        'privacidad',
      ],
      summary:
          'Espacio privado completamente separado de ~/CucuDrive donde nombres y contenidos se cifran en tu PC antes de subir a Google Drive.',
      details: [
        'Separación total en Drive: Se guarda en su propia carpeta «CucuDrive Bóveda» (excluida automáticamente de la sincronización normal incluso si sincronizas la raíz «/») para no mezclar nunca archivos planos y cifrados.',
        'Cifrado real en cliente (AES-256-GCM acelerado por hardware): Cifra tanto los nombres de archivos/carpetas (SIV determinista en formato .cv) como el contenido en streaming por bloques de 4 MiB autenticados. Ni Google ni terceros pueden leer qué hay dentro ni cómo se llaman tus carpetas.',
        'Dos modos a elegir en cada PC: «Unidad virtual cifrada» (se monta en Nautilus al desbloquear y al bloquear desaparece y borra toda caché temporal sin dejar rastro en claro en el SSD) o «Carpeta local sincronizada» (~/CucuDrive Bóveda para acceso 100 % offline a velocidad de SSD). Puedes cambiar de modo cuando quieras.',
        'Master Key + Clave de recuperación: Al crear la Bóveda recibes una clave de recuperación de 32 caracteres. Como los archivos se cifran con una Master Key envuelta, puedes cambiar tu contraseña o recuperar el acceso al instante sin re-cifrar ni volver a subir tus archivos.',
        'Control total de desbloqueo y privacidad: Incluye bloqueo automático por inactividad (15/30/60 min o Nunca), opción de recordar o no la clave en el llavero de Linux (desactivada por defecto) y limpieza automática de nombres de archivo en Actividad al bloquear.',
      ],
    ),
    _HelpTopic(
      title: 'Deduplicación y Ahorro por Hash MD5',
      icon: Icons.bolt_rounded,
      category: 'Rendimiento',
      badge: 'Ahorro de red',
      keywords: ['md5', 'hash', 'ahorro', 'deduplicacion', 'subida', 'ancho de banda', 'resubir'],
      summary:
          'Evita volver a subir gigabytes de archivos que ya existen en la nube comparando su huella criptográfica.',
      details: [
        'Antes de subir cualquier archivo a Google Drive, CucuDrive comprueba su huella criptográfica MD5.',
        'Si el archivo ya existe en tu Google Drive con el mismo contenido (por ejemplo, si copias una carpeta pesada o vinculas un nuevo PC que ya tiene los archivos), CucuDrive omite la subida automáticamente.',
        'Caché de MD5 persistente: No recalcula el hash de archivos que no hayan cambiado de tamaño ni de fecha de modificación, ahorrando lecturas de disco.',
        'En el panel puedes consultar en cualquier momento los ficheros y gigabytes exactos ahorrados.',
      ],
    ),
    _HelpTopic(
      title: '¿Cómo funciona la deduplicación si el archivo está cifrado?',
      icon: Icons.verified_user_outlined,
      category: 'Seguridad',
      badge: 'En tu PC',
      keywords: [
        'sha256',
        'hash',
        'deduplicacion',
        'cifrado',
        'encriptado',
        'fastcdc',
        'zero-knowledge',
        'boveda',
        'backups',
      ],
      summary:
          'La deduplicación ocurre en tu propio ordenador ANTES de cifrar; Google Drive nunca ve el contenido ni los hashes en claro.',
      details: [
        'En Backups cifrados (FastCDC + SHA-256 + AES-256-GCM): Es normal preguntarse cómo se pueden deduplicar datos cifrados. CucuDrive corta el archivo en bloques y calcula su SHA-256 en tu propio PC ANTES de cifrarlo. Después consulta tu catálogo privado (catalog.json.gz, que también sube cifrado a Drive) para saber qué bloques ya existen; solo cifra con nonce aleatorio AES-256-GCM y sube los bloques realmente nuevos.',
        'En la Bóveda cifrada: Cada archivo cifrado usa un salt/nonce aleatorio distinto. Para no re-subirlo ni re-descargarlo en cada arranque, CucuDrive guarda en tu índice local el tamaño, fecha y SHA-256 en claro junto al MD5 del archivo cifrado en Drive. Si ninguno cambió, se omiten transferencias innecesarias.',
        'Privacidad intacta (sin deduplicación entre usuarios): Todo el cálculo ocurre 100 % en tu equipo. Google Drive nunca conoce los hashes del contenido original ni se deduplica nunca con datos de otros usuarios.',
      ],
    ),
    _HelpTopic(
      title: 'Recuperación de Emergencia Offline (sin Google API)',
      icon: Icons.verified_user_rounded,
      category: 'Seguridad',
      badge: '100 % Offline',
      keywords: [
        'offline',
        'takeout',
        'google api',
        'emergencia',
        'descifrar',
        'sin conexion',
        'boveda',
        'backups',
        'cucupack',
        'cucuvault',
        'independencia',
      ],
      summary:
          'Descifra tu Bóveda y restaura tus Backups AES-256 sin usar Google Drive API ni tener cuenta vinculada.',
      details: [
        'Tus datos nunca quedan atrapados: si algún día Google Drive API deja de estar disponible o cambia, puedes descargar manualmente tus carpetas («CucuDrive Bóveda» o «CucuDrive Backups») desde drive.google.com (clic derecho → Descargar) o desde Google Takeout (https://takeout.google.com).',
        '¿Qué es Google Takeout? Es el servicio oficial y gratuito de Google (takeout.google.com) para exportar y descargar una copia completa de tus datos en archivos .zip sin usar APIs de terceros. Permite marcar solo Google Drive e incluso elegir únicamente las carpetas «CucuDrive Bóveda» o «CucuDrive Backups», ideal si ocupan decenas de gigabytes.',
        'Descargas grandes divididas en varios ZIP (-001, -002…): Cuando una carpeta supera ~2 GB, Google Drive la divide en varios ZIP. No hace falta mezclarlos a mano: descomprime todas las partes en una misma carpeta padre y selecciónala en CucuDrive; el asistente unifica automáticamente todas las partes (plan.json, catalog.json.gz, snapshots, packs y archivos .cv).',
        'Recuperación de Bóveda offline: en la pestaña Bóveda (incluso sin vincular Google Drive) pulsa «Recuperar offline (sin Google API)», elige la carpeta descargada o la raíz descomprimida de Takeout, introduce tu contraseña o clave de recuperación y elige dónde guardar tus archivos descifrados.',
        'Restauración de Backups offline: en la pestaña Backups pulsa «Recuperar offline (Takeout)», selecciona toda la carpeta «CucuDrive Backups» o solo la carpeta de un plan concreto (plan_…) y CucuDrive detectará automáticamente tus planes, puntos temporales y contenedores .cucupack, verificando el SHA-256 de cada bloque.',
        'Formatos 100 % abiertos y autocontenidos (GNU GPLv3): todos los metadatos necesarios (cucuvault.json, plan.json, catalog.json.gz y snapshots) viven dentro de tus propias carpetas en Drive usando criptografía estándar (PBKDF2-HMAC-SHA256 + AES-256-GCM). No dependes de ningún servidor externo.',
      ],
    ),
    _HelpTopic(
      title: 'Vigilancia en Tiempo Real (inotify recursivo)',
      icon: Icons.visibility_rounded,
      category: 'Sincronización',
      badge: 'Tiempo real',
      keywords: ['inotify', 'vigilancia', 'recursivo', 'rsync', 'guardado atomico', 'subcarpetas'],
      summary:
          'Detección instantánea de cambios en cualquier nivel de subcarpetas en Ubuntu.',
      details: [
        'El vigilante recursivo inotify detecta la creación, modificación, movimiento o eliminación de archivos en milisegundos.',
        'Soporte de guardado atómico: Detecta renombrados rápidos de herramientas como LibreOffice, KeePassXC, editores de código y rsync (archivos .tmp a nombre definitivo).',
        'Supresión de eco: Evita bucles de re-sincronización provocados por las propias descargas de la aplicación.',
      ],
    ),
    _HelpTopic(
      title: 'Subidas Reanudables por Bloques (Resumable Upload)',
      icon: Icons.replay_rounded,
      category: 'Rendimiento',
      badge: 'Resiliencia',
      keywords: ['resumable', 'bloques', 'chunked', 'reanudar', 'cortes', 'archivos grandes', 'iso'],
      summary:
          'Transmisión en bloques de 8 a 16 MiB que permite reanudar desde el byte exacto ante cortes o reinicios.',
      details: [
        'Control estricto de memoria RAM: Lee los archivos directamente del disco en bloques adaptativos, manteniendo el consumo de memoria en ~20 MB incluso con archivos de 50 GB.',
        'Recuperación de sesión (subidas_activas.json): Si se desconecta la red o se apaga el equipo a mitad de una subida, al reiniciar se consulta el estado en Drive y se reanuda justo donde se interrumpió.',
        'Canal concurrente de doble vía (Full-Duplex): Puedes seguir descargando cambios pequeños (como fotos tomadas en el móvil) mientras hay una subida gigante en curso.',
      ],
    ),
    _HelpTopic(
      title: 'Sincronización Selectiva (Carpetas Omitidas)',
      icon: Icons.folder_off_outlined,
      category: 'Almacenamiento',
      badge: 'Ahorro de espacio',
      keywords: ['selectiva', 'omitir', 'excluir', 'backup', 'liberar espacio', 'carpetas'],
      summary:
          'Excluye carpetas completas en este PC para liberar espacio en disco manteniéndolas intactas en la nube.',
      details: [
        'Configurable tanto en Ajustes como justo después de vincular tu cuenta en Pantalla de Cuenta.',
        'Las carpetas omitidas se eliminan del disco local del equipo para liberar espacio inmediatamente, pero NUNCA se borran de Google Drive.',
        'Ahorro de cuota y CPU: El motor no desciende por carpetas omitidas ni en las consultas de Google Drive API ni en los escaneos de disco.',
        'Si en el futuro reactivas la carpeta, CucuDrive la volverá a descargar automáticamente desde Google Drive.',
      ],
    ),
    _HelpTopic(
      title: 'Escudo de Seguridad contra Borrado Masivo',
      icon: Icons.shield_rounded,
      category: 'Seguridad',
      badge: 'Protección',
      keywords: ['escudo', 'seguridad', 'borrado masivo', 'circuit breaker', 'papelera', 'restaurar'],
      summary:
          'Protege tus datos en la nube bloqueando eliminaciones accidentales masivas o discos desconectados.',
      details: [
        'Si se detecta el borrado de más de 500 archivos de golpe, o si la carpeta local/remota aparece vacía por error, el escudo bloquea la operación automáticamente.',
        'Evaluación separada: Distingue el borrado de carpetas vacías del borrado de archivos reales, para no bloquear limpiezas legítimas.',
        'Visor interactivo con 1 clic: Permite examinar todas las rutas bloqueadas y elegir si [Eliminar en Google Drive] o [Restaurar en este equipo].',
        'Papelera de seguridad local: Los archivos eliminados en la nube se respaldan primero en ~/.local/share/cucudrive/papelera_local. Puedes ver su tamaño y vaciarla abajo a la izquierda, o configurar su autoborrado automático en Ajustes → Sincronización.',
      ],
    ),
    _HelpTopic(
      title: 'Backups (Incremental Eterno, Retención y Recuperación)',
      icon: Icons.backup_rounded,
      category: 'Backups',
      badge: 'AES-256',
      keywords: [
        'backup',
        'copia',
        'seguridad',
        'incremental',
        'full',
        'fastcdc',
        'extensiones',
        'retencion',
        'activo',
        'inactivo',
        'politica',
        'restaurar',
        'formateo',
        'aes',
        'cifrado',
        'reclamation',
      ],
      summary:
          'Copias versionadas en «CucuDrive Backups» con retención Activo/Inactivo, FastCDC, compresión, cifrado AES-256-GCM y recuperación tras formateo.',
      details: [
        'FULL inicial + Incrementales eternos: Realiza la copia completa una sola vez; las ejecuciones siguientes solo transfieren bloques nuevos o modificados mediante segmentación por contenido (FastCDC + SHA-256).',
        'Retención por estado Activo / Inactivo: Los archivos que siguen existiendo en el PC (activos) nunca caducan. El contador de retención solo empieza a correr cuando una versión pasa a inactiva por modificación o por eliminación del PC.',
        'Políticas predefinidas y personalizadas: Elige 7, 30, 90 días o Ilimitada, o crea tus propias políticas controlando versiones máximas y días tras modificación o borrado.',
        'Pantalla dedicada y ejecución secuencial: Crea o edita planes desde una pantalla completa (incluso mientras otro backup está corriendo). Pulsa «Ejecutar todos los backups» para lanzar todos los planes del equipo uno a uno en orden, viendo en directo qué plan está Pendiente, En ejecución (FULL o Incremental), Completado, Con avisos o Con errores sin solapamientos.',
        'Gestión de avisos y errores en Actividad: Los archivos que desaparecen durante la copia no abortan el backup (se omiten con aviso, o en silencio si activas «Ignorar archivos desaparecidos o inexistentes» en el plan). Desde Actividad puedes marcar cada error o aviso como revisado, usar «Marcar todo revisado» o descartar notificaciones individuales para limpiar el indicador lateral.',
        'Recuperación tras cambio de PC o formateo: Cada plan guarda su manifiesto (plan.json) y catálogo en Google Drive. En un equipo nuevo pulsa «Descubrir backups en Drive» para restaurar al instante o retomar los incrementales.',
      ],
    ),
    _HelpTopic(
      title: 'Comandos y Scripts Previos y Posteriores al Backup',
      icon: Icons.terminal_rounded,
      category: 'Backups',
      badge: 'Pre / Post',
      keywords: [
        'script',
        'comando',
        'sh',
        'bash',
        'previo',
        'posterior',
        'pre',
        'post',
        'hook',
        'servicio',
        'systemctl',
        'mysqldump',
        'pg_dump',
        'ssh',
      ],
      summary:
          'Ejecuta comandos o scripts .sh antes y después de cada backup (localmente en Linux o por SSH remoto en planes SFTP) para preparar datos o detener/reiniciar servicios.',
      details: [
        'Backups locales vs. planes SFTP: En planes locales los comandos y scripts .sh se ejecutan en este PC con /bin/sh (respetando el shebang si tienen permiso +x). En planes SFTP se ejecutan por defecto en el servidor remoto a través de la conexión SSH activa, aunque también puedes elegir ejecutarlos en este PC si lo prefieres.',
        'Comando previo antes del escaneo: Se ejecuta antes de escanear las rutas origen para que dumps o archivos recién preparados entren en esa misma copia. Si el comando previo falla (código distinto de 0), el backup se aborta con error en Actividad y el comando posterior no se ejecuta.',
        'Comando posterior garantizado: Una vez iniciado el backup, el comando posterior se ejecuta siempre al terminar —incluso si el backup falla o se cancela— para asegurar que los servicios detenidos vuelvan a arrancar. Si el comando posterior falla tras una copia correcta, los datos quedan a salvo y el evento se registra como aviso (Warning) con su salida.',
        'Variables de entorno y registro en Actividad: Los scripts reciben CUCUDRIVE_PLAN_ID, CUCUDRIVE_PLAN_NAME, CUCUDRIVE_HOOK_PHASE (pre/post) y CUCUDRIVE_BACKUP_STATUS (running/success/warning/failed/cancelled), y tanto el resultado como cualquier error quedan registrados en el log de auditoría de Actividad.',
      ],
    ),
    _HelpTopic(
      title: 'Diario de Cambios en Backups (Journal y límite inotify)',
      icon: Icons.bolt_rounded,
      category: 'Backups',
      badge: 'Linux inotify',
      keywords: [
        'journal',
        'diario',
        'inotify',
        'max_user_watches',
        'escaneo normal',
        'limite',
        'carpetas',
        'sysctl',
        'acelerar',
        'persistente',
      ],
      summary:
          'Acelera las copias incrementales sin recorrer todo el disco y explica por qué un plan con muchas subcarpetas puede pasar a escaneo normal.',
      details: [
        'Cómo funciona: Tras la primera copia base, el Journal engancha vigilancia en tiempo real (inotify) sobre las carpetas del plan para detectar exactamente qué archivos cambian y evitar escanear cientos de miles de ficheros en cada incremental.',
        'Límite inotify del kernel de Linux: inotify consume 1 vigilante (watch) por cada subcarpeta del plan (no por archivo). Por defecto, Ubuntu suele fijar fs.inotify.max_user_watches en 65.536 (CucuDrive reserva 2.048 para el escritorio).',
        'Qué ocurre si un plan supera ese límite: CucuDrive desactiva automáticamente el diario en ese plan para no saturar el sistema, muestra un aviso leve «Diario: límite inotify» en la tarjeta del plan y continúa haciendo copias incrementales normales de forma segura.',
        'Opción recomendada (excluir o separar carpetas masivas): Si una subcarpeta concreta (cachés, metadatos de Jellyfin/Emby, librerías generadas, etc.) concentra decenas de miles de subdirectorios, añádela a exclusiones o muévela a un plan aparte sin Journal.',
        'Opción avanzada (ampliar el límite del kernel): Puedes aumentar fs.inotify.max_user_watches ejecutando en terminal «echo "fs.inotify.max_user_watches=524288" | sudo tee /etc/sysctl.d/99-cucudrive-inotify.conf && sudo sysctl --system» (o 1048576 si superas 500.000 carpetas) y luego salir completamente de CucuDrive y volver a abrirlo. Ten en cuenta que vigilar cientos de miles de carpetas incrementa el uso de RAM del kernel (~1 KB por carpeta).',
      ],
    ),
    _HelpTopic(
      title: 'Backups Remotos por SFTP (y Restauración Local o SFTP)',
      icon: Icons.dns_rounded,
      category: 'Backups',
      badge: 'SFTP / SSH',
      keywords: [
        'sftp',
        'ssh',
        'remoto',
        'servidor',
        'vps',
        'var/www',
        'root',
        'usuario',
        'url',
        'id_rsa',
        'id_ed25519',
        'ssh-copy-id',
        'clave ssh',
        'restaurar',
        'llavero',
      ],
      summary:
          'Respalda carpetas y ficheros individuales de servidores Linux por SFTP hacia Google Drive y restaura tanto en tu PC como de vuelta al servidor.',
      details: [
        'Carpetas y ficheros individuales: Además de carpetas completas (como /var/www), puedes añadir rutas de ficheros concretos (por ejemplo /var/spool/cron/crontabs/root). CucuDrive comprueba su existencia y permisos de lectura, y los respalda conservando su ruta y estructura original.',
        'Pegado rápido de URL SFTP: Al crear un plan elige «Servidor remoto (SFTP)» y pega directamente la dirección en «Pegar URL SFTP» — por ejemplo sftp://usuario@dominio-o-IP/var/www o sftp://root@dominio-o-IP/var/www (también admite puerto personalizado como sftp://root@dominio-o-IP:2222/var/www) para rellenar host, puerto, usuario y ruta automáticamente.',
        'Autenticación con Clave SSH (recomendada) o Contraseña: Detecta automáticamente tus claves en ~/.ssh/ (id_ed25519, id_rsa) o te permite elegir cualquier archivo de clave privada y copiar el comando «ssh-copy-id -i ~/.ssh/id_rsa.pub usuario@dominio-o-IP». Si usas contraseña o passphrase, se guarda cifrada en el llavero de Linux (nunca en texto plano ni en Drive).',
        'Incrementales rápidos, tolerancia a archivos efímeros y cancelación inmediata: Los archivos sin cambios se omiten sin descargarse y las rutas desaparecidas durante la copia se omiten con aviso (o sin aviso si activas «Ignorar archivos desaparecidos o inexistentes»). Puedes cancelar el backup al instante incluso durante el escaneo remoto.',
        'Restauración local o directa al servidor SFTP: Desde cualquier punto temporal o archivo histórico puedes restaurar a una carpeta local de tu PC o enviarlo de vuelta por SFTP (en su ruta original del servidor, como /var/www o /var/spool/cron/crontabs/root, o en una carpeta alternativa) con reemplazo atómico y verificación SHA-256.',
      ],
    ),
    _HelpTopic(
      title: 'Subidas Automáticas y Cámara en Android',
      icon: Icons.phone_android_rounded,
      category: 'Móvil',
      badge: 'Cámara',
      keywords: ['android', 'camara', 'fotos', 'dcim', 'subidas automaticas', 'galeria'],
      summary:
          'Copia de seguridad automática de tus fotos y vídeos hacia CucuDrive/Subidas automáticas/<Nombre del móvil>.',
      details: [
        'Sube automáticamente cualquier foto o vídeo nuevo tomado con la cámara hacia una única subcarpeta con el nombre de tu móvil (personalizable en Ajustes, sin subcarpetas por fechas) para diferenciar varios teléfonos.',
        'Políticas separadas para Fotos y Vídeos: Elige independientemente si subir todos, solo nuevos a partir de ahora o no subir.',
        'Historial anti-resubida: Guarda el registro de fotos y vídeos ya subidos; si los organizas o mueves en carpetas en Drive, el móvil no los volverá a subir.',
        'Explorador remoto completo: Navega por todo tu árbol de CucuDrive, visualiza fotos a pantalla completa con zoom y descarga o abre archivos bajo demanda.',
        'Protección Wi-Fi: Opción en Ajustes para sincronizar únicamente cuando el móvil esté conectado a una red Wi-Fi (con reintento automático al recuperar Wi-Fi).',
      ],
    ),
    _HelpTopic(
      title: 'Vinculación de Dispositivos sin Navegador',
      icon: Icons.qr_code_scanner_rounded,
      category: 'Conectividad',
      badge: '1-Clic',
      keywords: ['vincular', 'qr', 'cucu1', 'clave', 'sesion', 'movil a pc', 'sin navegador'],
      summary:
          'Conecta nuevos PCs o móviles escaneando un código QR en red local o con una clave de sesión CUCU1.',
      details: [
        'Vincular PC desde móvil con QR: Abre CucuDrive en el PC y pulsa «Vincular desde móvil con QR». Abre CucuDrive en el móvil, escanea la pantalla y el PC quedará vinculado en < 1 segundo.',
        'Clave CUCU1:...: Exporta una clave cifrada compacta desde tu dispositivo vinculado y pégala en otro sin necesidad de iniciar sesión en Google en el navegador de ese equipo.',
        'Exportar archivo de sesión (.json): Permite respaldar o transferir la configuración de cuenta de forma segura.',
      ],
    ),
    _HelpTopic(
      title: 'Configurar Google Drive API (Obtener tu propio client_id)',
      icon: Icons.vpn_key_outlined,
      category: 'Conectividad',
      badge: 'Guía OAuth',
      keywords: [
        'client_id',
        'client_secret',
        'credentials.json',
        'google cloud',
        'oauth',
        'api',
        '7 dias',
        'produccion',
        'publicar',
        'usuarios de prueba',
      ],
      summary:
          'Guía vigente de Google Cloud Console para crear tus propias credenciales gratuitas y evitar que la sesión caduque cada 7 días.',
      details: [
        'Paso 1 (Crear proyecto): Entra en console.cloud.google.com, pulsa el selector de proyectos (barra superior izquierda) → Proyecto nuevo (ej. Drive-Sync-Personal) → Crear y selecciónalo.',
        'Paso 2 (Habilitar API): Abre el menú lateral (☰) → APIs y servicios → Biblioteca, busca «Google Drive API» y pulsa Habilitar.',
        'Paso 3 (Pantalla de consentimiento): Ve a APIs y servicios → Pantalla de consentimiento de OAuth → Público → Comenzar. Selecciona Externo (Usuarios externos), rellena Nombre de la aplicación, Correo de asistencia y Contacto del desarrollador (tu Gmail), pulsa Guardar y continuar y luego Crear.',
        'Paso 4 (Usuario de prueba): En Pantalla de consentimiento de OAuth → Público → Usuarios de prueba, pulsa «+ ADD USERS», añade tu Gmail y guarda (Google bloquea el acceso en modo prueba si no estás en esta lista).',
        'Paso 5 (Generar client_id y client_secret): Ve a APIs y servicios → Credenciales (o Google Auth Platform → Clientes) → + CREAR CREDENCIALES → ID de cliente de OAuth → App de escritorio (Desktop app) → Crear. Descarga el archivo JSON e impórtalo en Cuenta Drive (o copia client_id y client_secret).',
        'Primer inicio de sesión: si aparece «Google no ha verificado esta aplicación», es normal al ser tu propio proyecto. Pulsa Configuración avanzada → Ir a [Nombre de tu app] (no seguro).',
        'Pasar a producción (sin caducidad de 7 días): Ve a APIs y servicios → Información de la marca. Rellena nombre y correo de asistencia, Página principal: https://tudominio.com, Política de privacidad: https://tudominio.com/privacidad, Dominios autorizados: tudominio.com (usa tu propio dominio o web) y tu correo en contacto del desarrollador. Pulsa Guardar, vuelve a Público y pulsa «Publicar aplicación».',
      ],
    ),
    _HelpTopic(
      title: 'Bandeja del Sistema y Funcionamiento en Segundo Plano',
      icon: Icons.inbox_rounded,
      category: 'Escritorio',
      badge: 'Linux Tray',
      keywords: ['tray', 'bandeja', 'segundo plano', 'minimizar', 'autostart', 'inicio'],
      summary:
          'Icono visual en la bandeja de Ubuntu con menús rápidos y ejecución continua.',
      details: [
        'Al cerrar la ventana (X), CucuDrive se minimiza a la bandeja del sistema y sigue vigilando y sincronizando en segundo plano.',
        'Icono de estado adaptativo: Verde (Al día), Azul animado (Sincronizando), Naranja (Pausado), Rojo (Atención).',
        'Menú contextual: Abrir CucuDrive, Abrir carpeta ~/CucuDrive, Pausar/Reanudar y Salir completamente.',
        'Autoinicio: Configurable en Ajustes para arrancar automáticamente al iniciar sesión en Ubuntu en modo normal o minimizado.',
      ],
    ),
    _HelpTopic(
      title: 'Atajos y Navegación Rápida',
      icon: Icons.keyboard_rounded,
      category: 'Escritorio',
      badge: 'Productividad',
      keywords: ['atajos', 'teclado', 'abrir nautilus', 'drive web', 'explorador'],
      summary:
          'Accesos directos para abrir carpetas locales en Nautilus y en Google Drive Web con 1 clic.',
      details: [
        'Botón «Abrir ~/CucuDrive»: Abre directamente el explorador de archivos nativo del sistema (Nautilus en GNOME / Ubuntu).',
        'Botón «Drive Web»: Abre la carpeta remota de CucuDrive directamente en tu navegador habitual.',
        'Historial de actividad: Cada elemento de la lista incluye accesos directos para abrir el archivo o mostrar su carpeta contenedora.',
      ],
    ),
  ];

  static const List<_HelpTopic> _androidTopicsEn = [
    _HelpTopic(
      title: 'How does CucuDrive work on Android?',
      icon: Icons.phone_android_rounded,
      category: 'General',
      badge: 'Mobile',
      keywords: ['android', 'google drive', 'uploads', 'cloud', 'storage', 'upload only'],
      summary:
          'Automatic camera backup to Google Drive and full on-demand cloud browser.',
      details: [
        'CucuDrive does not provide storage. It uses your own Google Drive account to sync and store your backups.',
        'Unlike the desktop client (which keeps a full local copy), Android runs in smart upload-only mode so it never fills your phone storage.',
        'Automatically uploads new camera photos and videos to CucuDrive/Subidas automáticas in Google Drive.',
        'If you delete photos or videos from your phone to free up space, they remain safely stored in Google Drive.',
        'You can also browse your full CucuDrive tree in the cloud and open or download any file on demand.',
      ],
    ),
    _HelpTopic(
      title: 'Automatic Camera Uploads & Anti-Reupload',
      icon: Icons.photo_camera_back_rounded,
      category: 'Camera',
      badge: 'Automatic',
      keywords: ['camera', 'photos', 'videos', 'dcim', 'gallery', 'screenshots', 'md5'],
      summary:
          'Automatically backs up DCIM/Camera without re-uploading files you already organized in Drive.',
      details: [
        'Watches /storage/emulated/0/DCIM/Camera by default; you can switch to Screenshots or Pictures in Settings.',
        'One folder per phone: Each phone uploads into Subidas automáticas/<Phone Name> (no date subfolders), customizable in Settings to keep devices clearly separated.',
        'Separate photo & video controls: In Settings (and before linking your account) you can independently choose for Photos and Videos whether to upload "All (existing & new)", "Only new from now on", or "Don\'t upload".',
        'Anti-reupload history: CucuDrive remembers uploaded files. Moving them into albums or deleting them from Drive will not trigger a re-upload.',
        'MD5 deduplication: Checks content hashes before transferring to avoid duplicates and save mobile data.',
      ],
    ),
    _HelpTopic(
      title: 'Encrypted Vault on Mobile (Zero-Knowledge)',
      icon: Icons.enhanced_encryption_rounded,
      category: 'Privacy',
      badge: 'AES-256-GCM',
      keywords: ['vault', 'encrypted', 'privacy', 'password', 'recovery key', 'aes'],
      summary:
          'Access the same encrypted Vault you use on PC, decrypting files on demand without leaving copies in your phone gallery.',
      details: [
        'Uses the exact same "CucuDrive Bóveda" folder as your PC: file/folder names (.cv) and contents are encrypted and decrypted strictly on your device.',
        'On-demand private cache: opening a file decrypts it into private internal app storage (hidden from Gallery) and lets you upload individual files, create folders, or delete items.',
        'Secure lock: tapping Lock or hitting the inactivity auto-lock timeout (5/15/30 min) clears the key from RAM and wipes all decrypted temp cache.',
        'Completely separate from Automatic Camera Uploads so regular camera photos and encrypted files never mix.',
      ],
    ),
    _HelpTopic(
      title: 'Browse Files, Photo Viewer & Manual Uploads',
      icon: Icons.folder_copy_rounded,
      category: 'Files',
      badge: 'On demand',
      keywords: ['files', 'browse', 'viewer', 'photos', 'zoom', 'download', 'upload'],
      summary:
          'Browse your entire CucuDrive cloud, view photos full-screen with zoom, and upload individual files.',
      details: [
        'From the Files tab you can open any folder in Google Drive and pull to refresh.',
        'Interactive photo viewer: Tap any image to view it full-screen with pinch-to-zoom, swipe across photos, or save locally.',
        'Upload files and create folders directly from the path toolbar.',
      ],
    ),
    _HelpTopic(
      title: 'Resumable Uploads for Large Videos',
      icon: Icons.replay_rounded,
      category: 'Performance',
      badge: 'Resilient',
      keywords: ['videos', 'large', 'resume', 'chunks', 'wifi', 'memory'],
      summary:
          'Large videos upload in chunks and resume from the exact byte after network drops.',
      details: [
        'Streams files in chunks from storage to keep RAM usage minimal.',
        'If coverage drops or Wi-Fi switches mid-upload, the next attempt resumes from the last byte confirmed by Google Drive.',
      ],
    ),
    _HelpTopic(
      title: 'Permissions, Background Battery & Wi-Fi Only',
      icon: Icons.battery_charging_full_rounded,
      category: 'Settings',
      badge: 'Recommended',
      keywords: ['permissions', 'storage', 'battery', 'background', 'wifi', 'mobile data'],
      summary:
          'Configure Android permissions so camera uploads run automatically without burning mobile data.',
      details: [
        'Photos and videos access is required so CucuDrive can monitor DCIM/Camera (or Screenshots/Pictures/Movies) and upload new media automatically.',
        'Unrestricted battery usage prevents Android from pausing uploads when the screen locks.',
        'Enable Wi-Fi only in Settings if you want automatic uploads to wait for Wi-Fi.',
      ],
    ),
    _HelpTopic(
      title: 'Pair Your Account with QR Code or CUCU1 Key',
      icon: Icons.qr_code_scanner_rounded,
      category: 'Connectivity',
      badge: '1-Click',
      keywords: ['pair', 'qr', 'cucu1', 'key', 'session', 'pc', 'no browser'],
      summary:
          'Link your phone to Google Drive by scanning a QR from your PC without adding your Gmail to the phone.',
      details: [
        'From a linked PC, open Drive Account → Show pairing QR code and scan it from your phone.',
        'You can also authorize a new PC from your linked phone by scanning the PC QR code, or paste a CUCU1: session key.',
      ],
    ),
    _HelpTopic(
      title: 'Set Up Google Drive API (Get Your Own client_id)',
      icon: Icons.vpn_key_outlined,
      category: 'Connectivity',
      badge: 'OAuth Guide',
      keywords: [
        'client_id',
        'client_secret',
        'credentials.json',
        'google cloud',
        'oauth',
        'api',
        '7 days',
        'production',
        'publish',
        'test users',
      ],
      summary:
          'Current Google Cloud Console steps to create free OAuth credentials and prevent 7-day token expiration.',
      details: [
        'Step 1 (Create project): Open console.cloud.google.com, click the top-left project selector → New Project (e.g. Drive-Sync-Personal) → Create and select it.',
        'Step 2 (Enable API): Open the left menu (☰) → APIs & Services → Library, search for «Google Drive API», and click Enable.',
        'Step 3 (OAuth consent screen): Go to APIs & Services → OAuth consent screen → Audience → Get started. Choose External, fill App name, User support email, and Developer contact email (your Gmail), and complete the wizard.',
        'Step 4 (Add test user): Under OAuth consent screen → Audience → Test users, click «+ ADD USERS», enter your Gmail, and Save.',
        'Step 5 (Create credentials): Go to APIs & Services → Credentials (or Google Auth Platform → Clients) → + CREATE CREDENTIALS → OAuth client ID → Desktop app → Create. Download the JSON file and import it in Drive Account.',
        'First sign-in notice: if Google shows «Google hasn\'t verified this app», click Advanced → Go to [Your app name] (unsafe) — this is normal for your own personal project.',
        'Publish to production (avoid 7-day expiry): Go to APIs & Services → Branding. Set Homepage: https://yourdomain.com, Privacy Policy: https://yourdomain.com/privacy, Authorized domains: yourdomain.com (use your own domain or website), and your email as developer contact. Click Save, return to Audience, and click «Publish app».',
      ],
    ),
    _HelpTopic(
      title: 'Verified Updates & Privacy',
      icon: Icons.verified_user_rounded,
      category: 'Security',
      badge: 'Signed',
      keywords: ['updates', 'apk', 'signature', 'sha256', 'privacy', 'security'],
      summary:
          'Direct HTTPS connection to Google Drive API and cryptographic verification on every update.',
      details: [
        'CucuDrive talks directly over HTTPS to official Google Drive servers with no third-party relay.',
        'App updates verify Ed25519 signatures and SHA-256 checksums before installing.',
      ],
    ),
  ];

  static const List<_HelpTopic> _desktopTopicsEn = [
    _HelpTopic(
      title: 'What is CucuDrive and how does it work?',
      icon: Icons.cloud_sync_rounded,
      category: 'General',
      badge: 'Native',
      keywords: ['architecture', 'google drive', 'sync', 'daemon', 'native'],
      summary:
          'Smart, silent Google Drive sync and backup client for Ubuntu and Android with zero external CLI dependencies.',
      details: [
        'CucuDrive does not provide storage. It uses your own Google Drive account to sync and store your backups.',
        'Communicates directly with Google Drive API v3 over streaming HTTPS without external CLI processes.',
        'On Ubuntu Desktop it keeps ~/CucuDrive bidirectionally synced, supports the CucuDriveCloud virtual drive, and runs versioned Backups.',
        'Instant startup (< 0.1 s): Loads the local index immediately and checks cloud changes silently via /drive/v3/changes.',
      ],
    ),
    _HelpTopic(
      title: 'Virtual Drive (CucuDriveCloud)',
      icon: Icons.storage_rounded,
      category: 'Storage',
      badge: 'On demand',
      keywords: ['virtual drive', 'cucudrivecloud', 'webdav', 'nautilus', 'cache', 'no space'],
      summary:
          'Browse and open your entire Google Drive in Nautilus without using local disk space.',
      details: [
        'Enable the CucuDriveCloud switch on the Sync screen to mount your Google Drive in Nautilus via local WebDAV.',
        'Can run simultaneously alongside ~/CucuDrive bidirectional sync and versioned Backups.',
        'Includes an automatic LRU cache for smooth streaming and fast file opening, with a 1-click Clear cache button.',
      ],
    ),
    _HelpTopic(
      title: 'Encrypted Vault (Zero-Knowledge Names & Contents)',
      icon: Icons.enhanced_encryption_rounded,
      category: 'Safety',
      badge: 'AES-256-GCM',
      keywords: [
        'vault',
        'encrypted',
        'zero-knowledge',
        'aes',
        'recovery key',
        'virtual drive',
        'privacy',
      ],
      summary:
          'Dedicated private space completely separate from ~/CucuDrive where file names and contents are encrypted locally before uploading to Google Drive.',
      details: [
        'Isolated in Google Drive: Stored in its own "CucuDrive Bóveda" folder (auto-excluded from regular sync even when syncing root "/") so plaintext and encrypted files never mix.',
        'Client-side AES-256-GCM encryption (hardware accelerated): Encrypts both file/folder names (deterministic SIV .cv) and streaming 4 MiB authenticated content chunks. Neither Google nor third parties can read file names or contents.',
        'Two user-selectable modes per PC: "Encrypted virtual drive" (mounts in Nautilus when unlocked; unmounts and wipes all temporary cache when locked with zero plaintext left on SSD) or "Local synced folder" (~/CucuDrive Bóveda for full offline SSD speed). You can switch modes anytime.',
        'Master Key + Recovery Key: Creating a Vault generates a 32-character recovery key. Because files use a wrapped Master Key, changing your password or recovering access is instant without re-encrypting any files.',
        'Auto-lock & privacy controls: Configurable inactivity auto-lock (15/30/60 min or Never), optional Linux keyring auto-unlock (off by default), and automatic clearing of filenames from Activity upon lock.',
      ],
    ),
    _HelpTopic(
      title: 'MD5 Deduplication & Bandwidth Savings',
      icon: Icons.bolt_rounded,
      category: 'Performance',
      badge: 'Network saver',
      keywords: ['md5', 'hash', 'savings', 'deduplication', 'upload', 'bandwidth'],
      summary:
          'Avoids re-uploading gigabytes of files already in Google Drive by comparing MD5 hashes.',
      details: [
        'Before uploading, CucuDrive checks whether an identical MD5 file already exists in Google Drive.',
        'Persistent MD5 cache avoids re-hashing unchanged files across restarts.',
      ],
    ),
    _HelpTopic(
      title: 'How does deduplication work when files are encrypted?',
      icon: Icons.verified_user_outlined,
      category: 'Safety',
      badge: 'Client-side',
      keywords: [
        'sha256',
        'hash',
        'deduplication',
        'encrypted',
        'encryption',
        'fastcdc',
        'zero-knowledge',
        'vault',
        'backups',
      ],
      summary:
          'Deduplication happens locally on your PC BEFORE encryption; Google Drive never sees plaintext contents or hashes.',
      details: [
        'Encrypted Backups (FastCDC + SHA-256 + AES-256-GCM): Chunking and SHA-256 hashing run on your own PC BEFORE encrypting. CucuDrive checks your private catalog (catalog.json.gz, also uploaded encrypted to Drive) to see which chunks already exist, then encrypts with a random nonce and uploads ONLY new chunks.',
        'Encrypted Vault: Each encrypted file uses a unique random salt/nonce. To avoid unnecessary re-uploads or re-downloads, CucuDrive tracks local size, mtime, and plaintext SHA-256 alongside the remote encrypted file MD5 in your local index.',
        'Zero external deduplication: All hashing stays strictly on your own device; Google Drive never sees plaintext hashes and data is never deduplicated across different users.',
      ],
    ),
    _HelpTopic(
      title: 'Emergency Offline Recovery (No Google API Needed)',
      icon: Icons.verified_user_rounded,
      category: 'Safety',
      badge: '100% Offline',
      keywords: [
        'offline',
        'takeout',
        'google api',
        'emergency',
        'decrypt',
        'vault',
        'backups',
        'cucupack',
        'cucuvault',
        'lock-in',
      ],
      summary:
          'Decrypt your Vault and restore AES-256 Backups locally without Google Drive API or even a linked account.',
      details: [
        'Zero lock-in peace of mind: even if Google Drive API ever becomes unavailable, you can manually download your "CucuDrive Bóveda" or "CucuDrive Backups" folders from drive.google.com (right-click → Download) or Google Takeout (https://takeout.google.com).',
        'What is Google Takeout? It is Google’s official, free data export tool (takeout.google.com) that packages your account data into .zip files without using third-party APIs. You can select Drive only — and even pick just "CucuDrive Bóveda" or "CucuDrive Backups" — making it ideal for multi-gigabyte backups.',
        'Large multi-part ZIP downloads (-001, -002…): When a folder exceeds ~2 GB, Google Drive splits it into multiple ZIPs. You do not need to merge them manually: extract all parts into the same parent folder and pick that folder in CucuDrive — the wizard merges all parts automatically.',
        'Offline Vault recovery: open the Vault tab (works even with no Google account connected), click "Recuperar offline (sin Google API)", pick your downloaded folder or extracted Takeout root, enter your password or recovery key, and decrypt straight to disk.',
        'Offline Backup restore: open the Backups tab, click "Recuperar offline (Takeout)", select either the full "CucuDrive Backups" folder or just a single plan folder (plan_…), and CucuDrive discovers all plans, snapshots, and .cucupack containers locally with full SHA-256 chunk verification.',
        '100% open, self-contained formats (GNU GPLv3): all metadata (cucuvault.json, plan.json, catalog.json.gz, snapshots) lives inside your own Drive folders using standard PBKDF2-HMAC-SHA256 + AES-256-GCM cryptography.',
      ],
    ),
    _HelpTopic(
      title: 'Real-Time Watching (Recursive inotify)',
      icon: Icons.visibility_rounded,
      category: 'Sync',
      badge: 'Real-time',
      keywords: ['inotify', 'watch', 'recursive', 'rsync', 'atomic save', 'subfolders'],
      summary:
          'Instant detection of changes at any subfolder depth on Linux, including atomic saves and rsync.',
      details: [
        'Recursively watches every folder inside ~/CucuDrive so creations, edits, moves, and deletions sync within seconds.',
        'Atomic-save support handles rename-based saves from LibreOffice, KeePassXC, IDEs, and rsync cleanly.',
      ],
    ),
    _HelpTopic(
      title: 'Chunked Resumable Uploads',
      icon: Icons.replay_rounded,
      category: 'Performance',
      badge: 'Resilient',
      keywords: ['resumable', 'chunks', 'resume', 'large files', 'iso', 'ram'],
      summary:
          'Streams 8–16 MiB chunks with ~20 MB RAM usage and resumes from the exact byte after interruptions.',
      details: [
        'Active upload sessions persist in subidas_activas.json so restarts or network drops never start a multi-gigabyte upload over.',
        'Full-duplex channel lets small remote changes download in parallel while a huge upload is running.',
      ],
    ),
    _HelpTopic(
      title: 'Selective Sync (Omitted Folders)',
      icon: Icons.folder_off_outlined,
      category: 'Storage',
      badge: 'Disk saver',
      keywords: ['selective', 'omit', 'exclude', 'folders', 'free space'],
      summary:
          'Exclude folders on this PC to save local disk space while keeping them untouched in Google Drive.',
      details: [
        'Available in Settings and right after connecting your account.',
        'Omitted folders are removed locally to reclaim disk space, but are NEVER deleted from Google Drive.',
        'Re-enabling a folder later automatically downloads it back from Google Drive.',
      ],
    ),
    _HelpTopic(
      title: 'Mass-Deletion Safety Shield',
      icon: Icons.shield_rounded,
      category: 'Security',
      badge: 'Protection',
      keywords: ['shield', 'safety', 'mass deletion', 'circuit breaker', 'restore'],
      summary:
          'Protects your cloud files by blocking accidental mass deletions or unmounted drives.',
      details: [
        'Automatically pauses cloud deletions if a large number of files disappear locally at once.',
        'Inspect every protected path in the interactive viewer and choose [Delete in Google Drive] or [Restore on this PC] in 1 click.',
      ],
    ),
    _HelpTopic(
      title: 'Backups (Forever Incremental, Pause, Retention & Recovery)',
      icon: Icons.backup_rounded,
      category: 'Backups',
      badge: 'AES-256',
      keywords: ['backup', 'incremental', 'full', 'fastcdc', 'retention', 'active', 'inactive', 'pause', 'restore', 'aes'],
      summary:
          'Versioned backups in "CucuDrive Backups" with Active/Inactive retention, FastCDC deduplication, AES-256-GCM encryption, and plan pause.',
      details: [
        'Initial FULL + forever incrementals: Only changed blocks (FastCDC + SHA-256) are uploaded after the first run.',
        'Active / Inactive retention: Active files on your PC never expire; retention timers only start when a version becomes inactive.',
        'Pause plans anytime for a few hours, a few days, or indefinitely without affecting existing backups.',
        'Dedicated editor & sequential queue: Create plans in a full-page screen even while another backup is running. Click "Ejecutar todos los backups" to run every plan one by one in order, displaying live status per plan (Pending, Running FULL/Incremental, Completed, Warnings, or Errors) without overlap.',
        'Error & alert review in Activity: Vanished files during a backup are skipped with a warning (or silently if "Ignore vanished/missing files" is enabled). Mark individual alerts or all alerts as reviewed, or dismiss notifications to clear the sidebar badge automatically.',
        'Disaster recovery: Click "Discover backups in Drive" on a fresh PC to restore or continue incremental backups immediately.',
      ],
    ),
    _HelpTopic(
      title: 'Pre-Backup & Post-Backup Commands and Scripts',
      icon: Icons.terminal_rounded,
      category: 'Backups',
      badge: 'Pre / Post',
      keywords: [
        'script',
        'command',
        'sh',
        'bash',
        'pre',
        'post',
        'hook',
        'service',
        'systemctl',
        'dump',
        'ssh',
      ],
      summary:
          'Run custom shell commands or .sh scripts before and after each backup (locally on Linux or over SSH on SFTP plans) to stop/start services or prepare dumps.',
      details: [
        'Local vs. SFTP execution: Local plans run commands and .sh scripts on this PC via /bin/sh. SFTP plans run them on the remote server over the active SSH connection by default (with an option to run them locally on this PC instead).',
        'Pre-backup hook runs before scanning: Files prepared or dumped by the pre-backup script are included in the same run. If it exits non-zero, the backup aborts with an error in Activity and the post-backup hook does not run.',
        'Guaranteed post-backup hook: Once a backup starts, the post-backup hook always runs on completion—even if the backup fails or is cancelled—so stopped services are restarted. A failing post-backup hook logs a Warning in Activity without discarding the completed backup.',
        'Environment variables & Activity log: Scripts receive CUCUDRIVE_PLAN_ID, CUCUDRIVE_PLAN_NAME, CUCUDRIVE_HOOK_PHASE, and CUCUDRIVE_BACKUP_STATUS, with output and exit codes logged in Activity.',
      ],
    ),
    _HelpTopic(
      title: 'Backup Change Journal & Linux inotify Limit',
      icon: Icons.bolt_rounded,
      category: 'Backups',
      badge: 'Linux inotify',
      keywords: [
        'journal',
        'inotify',
        'max_user_watches',
        'normal scan',
        'limit',
        'folders',
        'sysctl',
        'fast incremental',
        'persistent',
      ],
      summary:
          'Speeds up incremental backups without scanning the whole disk, and explains why plans with huge folder trees fall back to standard scanning.',
      details: [
        'How it works: After the initial baseline backup, the Journal attaches real-time inotify watches to the plan folders so subsequent incrementals only process modified files instead of walking the entire disk.',
        'Linux kernel inotify limit: inotify uses 1 watch per subfolder (not per file). Ubuntu typically defaults fs.inotify.max_user_watches to 65,536 (CucuDrive reserves 2,048 watches for the desktop).',
        'Automatic safe fallback: If a plan has more subfolders than the safe watch budget, CucuDrive automatically disables the Journal for that plan, shows a subtle "inotify limit" notice on the plan card, and keeps running normal incremental backups safely.',
        'Recommended fix (exclude or split massive folders): If a cache or metadata tree (e.g. Jellyfin/Emby metadata or generated build folders) accounts for tens of thousands of subdirectories, exclude it or move it into a separate plan without Journal.',
        'Advanced fix (raise kernel limit): Run «echo "fs.inotify.max_user_watches=524288" | sudo tee /etc/sysctl.d/99-cucudrive-inotify.conf && sudo sysctl --system» (or 1048576 for >500k folders), then fully quit and reopen CucuDrive. Note that watching hundreds of thousands of folders uses additional kernel RAM (~1 KB per folder).',
      ],
    ),
    _HelpTopic(
      title: 'Remote SFTP Backups (Local & SFTP Restore)',
      icon: Icons.dns_rounded,
      category: 'Backups',
      badge: 'SFTP / SSH',
      keywords: [
        'sftp',
        'ssh',
        'remote',
        'server',
        'vps',
        'var/www',
        'root',
        'user',
        'url',
        'id_rsa',
        'id_ed25519',
        'ssh-copy-id',
        'restore',
        'keyring',
      ],
      summary:
          'Back up remote Linux server folders and individual files over SFTP to Google Drive and restore either locally or straight back to the SFTP server.',
      details: [
        'Folders and individual files: Add full directories (like /var/www) or individual files (such as /var/spool/cron/crontabs/root). CucuDrive verifies existence and read permissions and preserves each file\'s original path structure.',
        'Quick SFTP URL paste: When creating a plan, pick "Remote server (SFTP)" and paste a URL like sftp://user@domain-or-IP/var/www or sftp://root@domain-or-IP/var/www (custom ports like :2222 are also supported) to auto-fill host, port, user, and remote path.',
        'SSH key (recommended) or password auth: Auto-detects keys in ~/.ssh/ (id_ed25519, id_rsa), lets you pick any private key file, provides a 1-click ssh-copy-id helper, and stores passwords/passphrases securely in the Linux system keyring.',
        'Fast incrementals, vanished-file resilience & instant cancel: Unchanged files are skipped without downloading, vanished files are logged as warnings (or ignored silently if configured), and active SFTP scans can be cancelled immediately.',
        'Dual restore (Local or SFTP): Restore any snapshot, folder, or individual file to a local folder on your PC or directly back to the SFTP server (original path like /var/www or /var/spool/cron/crontabs/root, or a custom remote directory) with SHA-256 verification.',
      ],
    ),
    _HelpTopic(
      title: 'Browserless Device Pairing (QR / CUCU1)',
      icon: Icons.qr_code_scanner_rounded,
      category: 'Connectivity',
      badge: '1-Click',
      keywords: ['pair', 'qr', 'cucu1', 'key', 'session', 'no browser'],
      summary:
          'Link new PCs or phones via local QR code, CUCU1: key, or .json session file.',
      details: [
        'Scan a QR code from your linked mobile or desktop to authorize a new device in under a second.',
        'Export a compact CUCU1: key or .json session bundle to transfer access without signing into Gmail in another browser.',
      ],
    ),
    _HelpTopic(
      title: 'Set Up Google Drive API (Get Your Own client_id)',
      icon: Icons.vpn_key_outlined,
      category: 'Connectivity',
      badge: 'OAuth Guide',
      keywords: [
        'client_id',
        'client_secret',
        'credentials.json',
        'google cloud',
        'oauth',
        'api',
        '7 days',
        'production',
        'publish',
        'test users',
      ],
      summary:
          'Up-to-date Google Cloud Console guide to create free OAuth credentials and avoid 7-day token expiration.',
      details: [
        'Step 1 (Create project): Open console.cloud.google.com, click the top-left project selector → New Project (e.g. Drive-Sync-Personal) → Create, and make sure it is selected.',
        'Step 2 (Enable API): Open the left menu (☰) → APIs & Services → Library, search for «Google Drive API», and click Enable.',
        'Step 3 (OAuth consent screen): Go to APIs & Services → OAuth consent screen → Audience → Get started. Choose External, fill App name, User support email, and Developer contact email (your Gmail), click Save and continue, then Create.',
        'Step 4 (Add test user): Under OAuth consent screen → Audience → Test users, click «+ ADD USERS», add your Google email, and Save.',
        'Step 5 (Create credentials): Go to APIs & Services → Credentials (or Google Auth Platform → Clients) → + CREATE CREDENTIALS → OAuth client ID → Desktop app → Create. Download the JSON file and import it in Drive Account (or copy client_id and client_secret).',
        'First sign-in warning: Google displays «Google hasn\'t verified this app» because you just created your own project. Click Advanced → Go to [Your app name] (unsafe) to authorize.',
        'Move to production (avoid 7-day token expiry): Go to APIs & Services → Branding. Fill App name, Support email, Application home page: https://yourdomain.com, Privacy policy link: https://yourdomain.com/privacy, Authorized domains: yourdomain.com (use your own domain or website), and Developer contact email. Click Save, return to Audience, and click «Publish app».',
      ],
    ),
    _HelpTopic(
      title: 'System Tray & Background Operation',
      icon: Icons.inbox_rounded,
      category: 'Desktop',
      badge: 'Linux Tray',
      keywords: ['tray', 'background', 'minimize', 'autostart', 'languages', 'conf'],
      summary:
          'System tray status icon, background sync on window close, and custom .conf language files.',
      details: [
        'Closing the window (X) hides CucuDrive to the system tray so sync and scheduled backups keep running.',
        'Custom languages: In Settings → Language you can switch between Spanish and English or drop your own *.conf file inside the idiomas folder.',
      ],
    ),
  ];

  List<_HelpTopic> get _topics {
    final isEs = CucuI18n.instance.isSpanish;
    if (_isAndroid) return isEs ? _androidTopics : _androidTopicsEn;
    return isEs ? _desktopTopics : _desktopTopicsEn;
  }

  List<String> get _categories {
    final allLabel = tr('help.all_categories');
    final set = {allLabel};
    for (final t in _topics) {
      set.add(t.category);
    }
    return set.toList();
  }

  List<_HelpTopic> get _filteredTopics {
    final allLabel = tr('help.all_categories');
    final validCats = _categories;
    final activeCat = (_selectedCategory != null && validCats.contains(_selectedCategory))
        ? _selectedCategory
        : null;
    return _topics.where((t) {
      final matchesQuery = t.matches(_query);
      final matchesCat = activeCat == null || activeCat == allLabel || t.category == activeCat;
      return matchesQuery && matchesCat;
    }).toList();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: CucuI18n.instance,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final t = Theme.of(context).textTheme;

        final content = ListView(
          padding: EdgeInsets.symmetric(
            horizontal: widget.isWide ? 24 : 16,
            vertical: 16,
          ),
          children: [
            _buildHeroBanner(context),
            if (!_isAndroid) ...[
              const SizedBox(height: 14),
              _buildOfflineRecoveryHighlight(context, scheme, t),
            ],
            const SizedBox(height: 14),
            _buildSearchBar(context, scheme),
            const SizedBox(height: 12),
            _buildCategoryFilters(context, scheme),
            const SizedBox(height: 14),
            if (_filteredTopics.isEmpty)
              _buildEmptyState(context, scheme, t)
            else
              for (final topic in _filteredTopics) _buildTopicCard(context, topic, scheme, t),
            const SizedBox(height: 16),
            _buildFooter(context, scheme, t),
            const SizedBox(height: 24),
          ],
        );

        if (widget.isWide) {
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: content,
            ),
          );
        }
        return content;
      },
    );
  }

  Widget _buildHeroBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: cucuBlue.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(Icons.help_outline_rounded, color: cucuBlue, size: 28),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        tr('help.title'),
                        style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: cucuBlue.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        'v$appVersion',
                        style: t.labelSmall?.copyWith(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: cucuBlue,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  _isAndroid ? tr('help.subtitle_android') : tr('help.subtitle_desktop'),
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineRecoveryHighlight(
    BuildContext context,
    ColorScheme scheme,
    TextTheme t,
  ) {
    final es = CucuI18n.instance.isSpanish;
    const okGreen = Color(0xFF22C55E);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            okGreen.withValues(alpha: 0.14),
            scheme.surfaceContainerHigh,
          ],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: okGreen.withValues(alpha: 0.45), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: okGreen.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: const Icon(Icons.verified_user_rounded, color: okGreen, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          es
                              ? 'Tus datos cifrados nunca quedan atrapados'
                              : 'Your encrypted data is never locked in',
                          style: t.titleSmall?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: okGreen.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: okGreen.withValues(alpha: 0.5)),
                          ),
                          child: Text(
                            es ? 'Recuperación local' : 'Local recovery',
                            style: t.labelSmall?.copyWith(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: okGreen,
                              letterSpacing: 0.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      es
                          ? 'Aunque Google Drive API falte algún día, baja tus carpetas desde drive.google.com o Google Takeout y descifra tu Bóveda o restaura tus Backups AES-256 directamente aquí, sin cuenta ni Internet.'
                          : 'Even if Google Drive API ever goes away, download your folders via drive.google.com or Google Takeout and decrypt your Vault or restore AES-256 Backups right here — no account or Internet required.',
                      style: t.bodySmall?.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.88),
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => showOfflineVaultRecoveryDialog(context),
                icon: const Icon(Icons.enhanced_encryption_rounded, size: 17),
                label: Text(es ? 'Descifrar Bóveda offline' : 'Decrypt Vault offline'),
              ),
              FilledButton.tonalIcon(
                onPressed: () => showOfflineBackupRecoveryDialog(context),
                icon: const Icon(Icons.restore_page_rounded, size: 17),
                label: Text(es ? 'Restaurar Backup offline' : 'Restore Backup offline'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar(BuildContext context, ColorScheme scheme) {
    return TextField(
      controller: _searchCtrl,
      onChanged: (v) => setState(() => _query = v),
      decoration: InputDecoration(
        hintText: tr('help.search_hint'),
        prefixIcon: const Icon(Icons.search_rounded, size: 20),
        suffixIcon: _query.isNotEmpty
            ? IconButton(
                icon: const Icon(Icons.clear_rounded, size: 18),
                onPressed: () {
                  _searchCtrl.clear();
                  setState(() => _query = '');
                },
              )
            : null,
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.4),
          ),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.4),
          ),
        ),
      ),
    );
  }

  Widget _buildCategoryFilters(BuildContext context, ColorScheme scheme) {
    final allLabel = tr('help.all_categories');
    final cats = _categories;
    final activeCat = (_selectedCategory != null && cats.contains(_selectedCategory))
        ? _selectedCategory
        : null;
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: cats.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, idx) {
          final cat = cats[idx];
          final isSelected = (activeCat == null && cat == allLabel) || activeCat == cat;
          return ChoiceChip(
            label: Text(cat),
            selected: isSelected,
            onSelected: (sel) {
              setState(() {
                _selectedCategory = sel ? cat : allLabel;
              });
            },
            selectedColor: cucuBlue.withValues(alpha: 0.18),
            labelStyle: TextStyle(
              color: isSelected ? cucuBlue : scheme.onSurfaceVariant,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              fontSize: 12,
            ),
          );
        },
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context, ColorScheme scheme, TextTheme t) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.search_off_rounded, size: 48, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              tr('help.no_results'),
              style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopicCard(
    BuildContext context,
    _HelpTopic topic,
    ColorScheme scheme,
    TextTheme t,
  ) {
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final badgeWidget = topic.badge == null
        ? null
        : Container(
            padding: const EdgeInsets.symmetric(
              horizontal: 7,
              vertical: 2,
            ),
            decoration: BoxDecoration(
              color: cucuBeak.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              topic.badge!,
              style: const TextStyle(
                color: cucuBeak,
                fontSize: 10,
                fontWeight: FontWeight.w700,
              ),
            ),
          );

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: scheme.surfaceContainerHigh,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            leading: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: cucuBlue.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(topic.icon, color: cucuBlue, size: 20),
            ),
            title: isCompact
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        topic.title,
                        style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      if (badgeWidget != null) ...[
                        const SizedBox(height: 4),
                        badgeWidget,
                      ],
                    ],
                  )
                : Row(
                    children: [
                      Expanded(
                        child: Text(
                          topic.title,
                          style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (badgeWidget != null) ...[
                        const SizedBox(width: 8),
                        badgeWidget,
                      ],
                    ],
                  ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                topic.summary,
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            childrenPadding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
            children: [
              const Divider(height: 16),
              for (final detail in topic.details)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        margin: const EdgeInsets.only(top: 6, right: 10),
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(
                          color: cucuBlue,
                          shape: BoxShape.circle,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          detail,
                          style: t.bodyMedium?.copyWith(
                            fontSize: 13,
                            height: 1.45,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFooter(BuildContext context, ColorScheme scheme, TextTheme t) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline_rounded, size: 16, color: scheme.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tr('help.footer', {'version': appVersion}),
              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

/// Diálogo modal auxiliar de Ayuda (para invocar desde menús o accesos directos si es necesario).
class HelpDialog extends StatelessWidget {
  const HelpDialog({super.key});

  static Future<void> show(BuildContext context) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => const HelpDialog(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Dialog(
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 760),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    tooltip: tr('common.close'),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Expanded(
              child: HelpScreen(isWide: false, embedded: true),
            ),
          ],
        ),
      ),
    );
  }
}
