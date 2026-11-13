# Mis Datos MX para iPhone (Swift / SwiftUI / WidgetKit)

Versión iOS nativa del widget de Android: muestra los **GB disponibles (plan + promociones)**, el consumo, los días restantes y la fecha de corte de tus líneas de **Telcel**, **Bait**, **Movistar** y **AT&T**.

> [!WARNING]
> **App no oficial.** Usa los mismos servicios que la web de cada compañía. Si alguna los cambia, el widget dejará de actualizarse para esa compañía.

## Instalar en tu iPhone (Apple ID gratis)

Requisitos: una Mac con **Xcode 16 o superior**, un cable y tu iPhone con **iOS 17 o superior**.

1. Abre `ios-app/MisDatosMX.xcodeproj` en Xcode.
2. **Firma** (una vez): selecciona el proyecto → target **MisDatosMX** → *Signing & Capabilities* → **Team** = tu Apple ID (*Add an Account…* si no aparece). Repite en el target **MisDatosWidgetExtension**.
3. Si Xcode dice que el identificador **ya está en uso**, abre `project.yml`, cambia `APP_ID_PREFIX: mx.misdatos.ios` por algo tuyo (ej. `mx.tunombre.misdatos`) y ejecuta `xcodegen generate` (o cambia `APP_ID_PREFIX` en *Build Settings* del proyecto). El App Group (`group.<prefijo>`) se ajusta solo.
4. En el iPhone activa **Ajustes → Privacidad y seguridad → Modo desarrollador** (te lo pide la primera vez) y reinicia.
5. Conecta el iPhone, elígelo arriba en Xcode y pulsa **▶︎ Run**.
6. La primera vez: **Ajustes → General → VPN y gestión de dispositivos →** tu Apple ID **→ Confiar**.

> [!IMPORTANT]
> Con un Apple ID **gratuito** el certificado dura **7 días**: después la app no abre hasta que vuelvas a pulsar ▶︎ Run en Xcode (tus líneas se conservan). Con la cuenta de desarrollador de pago dura un año.

## Uso

1. Abre **Mis Datos MX** → **+** → elige compañía, apodo y número a 10 dígitos → **Guardar y actualizar**.
   - **Telcel / AT&T:** escribe tu contraseña (se guarda en el Keychain).
   - **Bait:** solo el número.
   - **Movistar (beta):** toca **Iniciar sesión en Movistar** e inicia sesión en su portal (tiene reCAPTCHA). En cuanto entras, la app guarda tu sesión y regresa sola. Si expira, edita la línea y vuelve a iniciar sesión.
2. Agrega el widget: mantén presionada la pantalla de inicio → **+** → *Mis Datos MX* (chico, mediano o grande).
3. **Mantén presionado el widget → Editar widget** para elegir: línea 1 y línea 2 (lado a lado), **Medidor** o **Barra**, opacidad del fondo, color del texto (Automático/Blanco/Negro) e imagen de fondo (primero agrégala en la app: *Imágenes de fondo del widget*).
4. **Toca el medidor** para actualizar esa línea; toca el resto del widget para abrir su detalle (historial de 14 días, bolsas y pronóstico).
5. Opcional: en la app toca **Activar aviso de datos bajos** (avisa con menos de 1 GB o del 10%, una vez por ciclo).

## Diferencias con Android

| | Android | iPhone |
|---|---|---|
| Actualización automática | WorkManager cada 30 min | **iOS decide** cuándo refrescar el widget (timeline de 30 min + `BGAppRefreshTask`). Suele ser cada 30–60 min, menos con batería baja. El widget siempre muestra el último dato y lo marca *"☁ Sin actualizar desde…"* después de 3 h. |
| Fondo 0% transparente | Ve el fondo de pantalla | iOS **no permite** widgets realmente transparentes: con opacidad baja se ve el fondo genérico del sistema. Usa una **imagen de fondo** (ej. un recorte de tu fondo de pantalla) para simularlo. |
| "Actualizando…" | Texto en el pie | Las cifras parpadean mientras se actualiza (`invalidatableContent`). |
| Actualizaciones de la app | Descarga el APK de GitHub | No aplica: se instala con Xcode. |
| Reporte de errores | Pantalla propia | Los errores se ven en Xcode (*Window → Devices and Simulators → View Device Logs*). |
| AT&T | Aún no existe | **Nuevo** (ver abajo). |

## Estructura

```
ios-app/
├── project.yml              Definición del proyecto (XcodeGen). El .xcodeproj se genera de aquí.
├── MisDatosMX.xcodeproj     Proyecto listo para abrir.
├── MisDatosCore/            Swift Package SIN interfaz: compila en iOS y macOS (pruebas con `swift test`)
│   ├── Sources/MisDatosCore/
│   │   ├── Carrier.swift        Carrier + UsageProvider + CarrierError (qué se reintenta y qué no)
│   │   ├── UsageEntry.swift     Modelo y textos ("5.47 GB", "● 608 MB/d"…), utilidades de fecha
│   │   ├── Forecast.swift       "¿Me alcanza?", frescura, pie del widget, datos bajos, consumo por día
│   │   ├── HTTP.swift           URLSession ephemeral (cookies en memoria) inyectable en pruebas
│   │   ├── TelcelClient.swift   Login SSO (u OIDC) → token B2F → Home Wave → revocar SSO (siempre)
│   │   ├── HomeFlowParser.swift Suma bolsas 0-0-0 + 0-1-0 y extrae el corte
│   │   ├── BaitClient.swift     GET por número + parser
│   │   ├── MovistarClient.swift p_id → respuesta AES-256-GCM (CryptoKit) → parser
│   │   ├── CryptoJSAES.swift    EVP_BytesToKey (MD5) + AES-256-CBC (CommonCrypto), compatible con CryptoJS
│   │   ├── ATTClient.swift      AT&T: GET / (__sk) → login cifrado → fetchUserBalances → logout
│   │   ├── Storage.swift        App Group, Keychain, líneas, caché e historial
│   │   ├── UsageRepository.swift Un solo punto de acceso; consultas UNA POR UNA (en el proceso y entre app/widget)
│   │   └── LowDataNotifier.swift Notificación de datos bajos (una vez por ciclo)
│   └── Tests/                   XCTest con datos inventados (parsers, cifrado, clientes con servidor falso, pronóstico)
├── Shared/                  Código de interfaz común a la app y al widget (medidor, barra, paleta, fondos, intents)
├── App/                     App SwiftUI (líneas, edición, detalle con gráfica, login de Movistar en WKWebView, fondos)
├── Widget/                  Extensión WidgetKit (timeline, configuración por widget, botón de actualizar)
└── Config/                  Info.plist, entitlements (App Group) e íconos
```

Agregar una compañía: un caso nuevo en `Carrier` (+ su rama en `makeProvider`, el `switch` no compila si falta) y una clase que implemente `UsageProvider` con sus pruebas. El widget y las pantallas no cambian.

## Desarrollo

```sh
cd ios-app/MisDatosCore && swift test            # 48 pruebas del núcleo, sin simulador
cd ios-app && xcodegen generate                  # solo si cambias project.yml (brew install xcodegen)
xcodebuild -project MisDatosMX.xcodeproj -scheme MisDatosMX -destination 'generic/platform=iOS' build CODE_SIGNING_ALLOWED=NO
```

CI: `.github/workflows/ios.yml` corre las pruebas y compila con cada push que toque `ios-app/`.

### Reglas que se conservan del proyecto Android (ver `AGENTS.md`)
- El SSO de Telcel se revoca **siempre** al terminar (también si algo falla); AT&T cierra sesión igual.
- Las consultas van una por una (`AsyncLock` en el proceso + `flock` en el App Group entre la app y el widget).
- Solo los errores de **red** se reintentan (una vez, y el widget vuelve en 10 min). Contraseña incorrecta, bloqueo o sesión expirada **nunca**.
- Llaves públicas (Basic de Telcel, x-ord-service de Bait, guardString de Movistar) se leen del sitio solo si la conocida falla, una vez.
- Contraseñas y token `p_id` solo en el **Keychain** (`AfterFirstUnlockThisDeviceOnly`), nunca en UserDefaults ni en logs.

## AT&T (beta, sin probar con cuentas reales)

Implementado con lo documentado en [`docs/carriers-api.md`](../docs/carriers-api.md) §2. Lo que **no** está confirmado y conviene verificar con una cuenta real:

- **Formato del error de login.** No está documentado: cualquier respuesta sin `token` se trata como contraseña incorrecta (no se reintenta, para no bloquear la cuenta).
- **Prepago (AT&T Go).** Se envía `balance_type: 1` y se lee `MTX_SS_GetBalanceOutVO.BalanceVO.AllowanceVO[]`; si no trae bolsas, se intenta `fetchFenixBalances` con el mismo parser.
- **Respaldo `__kf`.** Si el sitio deja de traer `<meta name="__sk">` solo se usa el valor documentado para `__kf = 334dcbed`.

Para verificar a mano que el sitio sigue igual (sin credenciales):

```sh
curl -s -c /tmp/att.txt https://miattweb.att.com.mx/ | grep -o '<meta name="__[a-z]*" content="[^"]*">'
# Debe imprimir las metas __kf y __sk. Borra /tmp/att.txt después.
```

## Créditos

Basado en la app Android de este repositorio y en [amaynez/telcel-widget-agy](https://github.com/amaynez/telcel-widget-agy) (Armando Maynez).
