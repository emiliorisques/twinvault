# Traspaso para Codex: pila F1 / F1.1 de TwinVault, revisión de conjunto antes de `main`

16 dic 2026. Claude. Encargo de Emilio en el chat: «Sí, prepárala» (preparar la pila para que Codex la revise de una
vez). Esta rama añade esta nota y un arreglo de una línea para dos pruebas de atajos que fallaban (ver «Pruebas»).

## Qué se pide a Codex

Revisión de conjunto de `main..claude/twinvault-f11-solo-resumen` (punta `37c5bc9`): 133 commits, 149 archivos,
unas 45.300 líneas añadidas. Muchos tramos ya tuvieron revisiones de Codex por separado; lo que nunca se ha revisado es
**la pila junta**: cómo encajan los tramos entre sí después de las uniones y los rebases, y los tramos que solo tienen
revisión propia. Después hace falta el OK de Emilio para llevarla a `main`.

Rama de esta nota: `claude/twinvault-revision-f1` = punta + este archivo + el arreglo de los atajos. Worktree `~/dev/wt-twinvault-revision-f1`.
Sin push (el repositorio no tiene remoto).

## Tramos, en orden de la pila

| # | Rama | Punta | Fecha | Qué trae | Revisión que consta en los commits |
|---|---|---|---|---|---|
| 1 | `step-a-automatic-flow` | `dd96b9c` | 2 dic | Flujo automático tras la reunión, idioma mientras graba, modelos calientes | Propia |
| 2 | `claude/granola-import` | `ff752bb` | 6 dic | Importar de Granola, rediseño de la ventana, contexto de calendario | Codex r1–r4 |
| 3 | `claude/twinvault-mic-diarization` | `6ea0361` | 10 dic | Panel de reunión, borrado seguro de archivos | Panel r1 (propia) |
| 4 | `claude/twinvault-mejoras` | `0661c69` | 10 dic | Guardas del motor rápido, huecos con Whisper | Codex (`ef760b4`) |
| 5 | `claude/twinvault-eco` | `36bf145` | 11 dic | Eco de la llamada en el micrófono, huellas de voz por generación | Propia |
| 6 | `claude/twinvault-ollama-local` | `f27b8db` | 12 dic | Resumen con Ollama solo en local, guarda de dirección | Codex r3 citada en compartir |
| 7 | `claude/twinvault-compartir` | `a956d42` | 12 dic | «Compartir resumen» como borrador de Mail | Codex r2 |
| 8 | `claude/twinvault-calidad` | `0e22b68` | 12 dic | Catalán corto, filtro de alucinaciones | Codex r1 |
| 9 | `claude/twinvault-paquete-core-v2` | `337fd24` | 12 dic | Paquete `coos-communication-package/1` y emisor a Core (apagado por defecto) | Codex r1–r4, unión r1 |
| 10 | `claude/twinvault-atajos` | `f78d730` | 13 dic | Atajos globales ⌃⌥⌘M y ⌃⌥⌘N | r1 propia |
| 11 | `claude/twinvault-luz-grabando` | `d0d1dcb` | 13 dic | Tecla de Stream Deck roja mientras graba | r2–r3 propias |
| 12 | `claude/twinvault-inicio-grabacion` | `5f0c3f8` | 13 dic | Un solo inicio de grabación, visible y cancelable | Propia |
| 13 | `claude/twinvault-f1-encender` | `2a9db38` | 14 dic | Página «Company OS»: llave y pase de Cloudflare en el Llavero | **Ninguna** |
| 14 | `claude/twinvault-f11-solo-resumen` | `37c5bc9` | 14 dic | «Solo el resumen» (R15, contrato 1.1) | Dos propias |

«Revisión que consta» sale de los mensajes de commit; no se ha contrastado con las notas de Codex. Donde dice «propia»
o «ninguna», Codex no ha revisado ese tramo nunca.

**Prioridad sugerida para Codex:** 13 y 14 (lo que envía datos a Core y guarda credenciales), después 9 tras las
uniones, después 5, 10, 11, 12 y 1.

## Ramas que no entran

| Rama | Por qué |
|---|---|
| `claude/decisiones-f1` | Otra tarea: bandeja de decisiones MOCK (4 commits sobre `main`, 24 nov). No es parte de esta pila. |
| `claude/twinvault-panel-reunion` | Sus 2 commits ya están dentro con otro hash (`git cherry` los marca como iguales). |
| `claude/twinvault-paquete-core-2ad97c` | Versión anterior del paquete; rehecha en `claude/twinvault-paquete-core-v2`, que sí entra. |

Las ramas `backup/*` son copias de antes de uniones y rebases; no entran.

## Contrato 1.1 con Core

El esquema `coos-communication-package-1.1.schema.json` y los cinco casos de
`Tests/Fixtures/coos-communication-package-1.1/` son **idénticos byte a byte** (SHA-256) a los de
`company-os` rama `claude/comunicaciones-f11` (punta `e76c7553`, Core047), comprobado el 16 dic. Esa rama de Core
**no está en `main`** de company-os ni instalada en el Air: si cambia antes de entrar, hay que volver a copiar y
probar. El detalle de lo que encaja y lo que no está en `docs/core-paquete-discrepancias.md`.

## Pruebas

Xcode 27.2, macOS, 16 dic, con los paquetes fijados en `Package.resolved` (sin actualizar):

```
xcodebuild test -project TwinVault.xcodeproj -scheme TwinVault -destination 'platform=macOS' \
  -derivedDataPath <scratchpad>/dd-tv -skipPackageUpdates
```

**Con el arreglo de esta rama: 687 pasan, 0 fallan, 5 se omiten** (`** TEST SUCCEEDED **`, salida 0).

### Las dos pruebas de atajos que fallaban (arregladas en esta rama)

En la punta `37c5bc9`, sin arreglo: 685 pasan, **2 fallan**, 5 se omiten (`** TEST FAILED **`, salida 65):

```
MeetingTemplateTests.swift:186: error: -[TwinVaultTests.MeetingTemplateFileSafetyTests testInstalledShortcutsDoNotSwallowEachOther] : XCTUnwrap failed: expected non-nil value of type "GlobalHotKey"
MeetingTemplateTests.swift:210: error: -[TwinVaultTests.MeetingTemplateFileSafetyTests testRefusedShortcutLeavesTheFirstOneWorking] : XCTUnwrap failed: expected non-nil value of type "GlobalHotKey"
```

- Fallaban igual solas y sin paralelo, y **igual en la punta de `claude/twinvault-atajos` (`f78d730`)**: venían del
  tramo 10, no de la pila.
- Causa: las pruebas se ejecutan dentro de la app (`TEST_HOST` = TwinVault.app). Al aparecer, la vista principal
  registraba ⌃⌥⌘N para todo el sistema (`Views.swift:247`, `NewMeetingShortcut.shared.register`); la prueba intentaba
  registrar el mismo atajo, macOS lo rechazaba y `GlobalHotKey` devolvía `nil`. Queda confirmado porque, sin tocar las
  pruebas, al quitar ese registro pasan.
- Arreglo (solo código, `Sources/TwinVault/Presentation/MeetingPanel.swift`): `NewMeetingShortcut.register` no registra el
  atajo cuando la app es el anfitrión de las pruebas (variable `XCTestConfigurationFilePath`, que pone XCTest). Fuera de
  las pruebas nada cambia. **Ninguna prueba se ha modificado.**
- Para Codex: comprobar que esa variable no puede aparecer en un uso normal de la app y que el atajo se sigue
  registrando al abrirla (no se ha probado a mano).

### Omitidas (necesitan grabaciones privadas o mediciones, que no hay en este Mac)

`TimeToReadyBenchmarkTests.testPrivateTimeToReadyBeforeAndAfterStepA`,
`LocalTranscriptionBenchmarkTests.testPrivateAudioFixture`, `.testPrivateChannelAlignmentFixture`,
`.testPrivateDiarizationFixture`, `RelatedMeetingsMeasurementTests.testMeasureRelatedMeetingsBeforeAndAfterEmails`.

## Revisión de Codex (16 dic, ~23:17)

Bloque 1, estática, en `a0feab5`, solo lectura y sin red; enviada por la sesión «Coordinación de tareas diarias».
Respuesta completa en `CompanyOS-private/codex/respuesta-twinvault-f1.md`.

- **CONFORME en el alcance estático revisado**, sin P1/P2/P3. Codex dice expresamente que no es una validación exhaustiva
  de los 133 commits: priorizó los tramos 13 y 14, su encaje con el emisor y `3acef53`; los demás tramos y el atajo a mano
  quedan sin validar del todo.
- Sobre `3acef53`: no puede garantizar que `XCTestConfigurationFilePath` no aparezca fuera de XCTest (un entorno puesto a
  propósito podría heredarla). En ese caso solo se perdería el atajo ⌃⌥⌘N en esa sesión; la app no la pone en uso normal.
- No ejecutó `xcodebuild`: los 687 / 0 / 5 son la ejecución de Claude, no una verificación independiente.

## Qué no se verificó

- Nada contra Core real ni contra el Air: el emisor sigue apagado por defecto y no se ha encendido.
- La app no se ha abierto a mano en esta comprobación; solo compilación y pruebas automáticas.
- No se ha leído el código de la pila línea a línea: eso es la revisión de Codex.

## Riesgos

- La pila es grande y lleva uniones y rebases encadenados (`backup/*` lo atestigua). Un fallo de unión puede esconderse
  entre tramos que por separado estaban bien.
- `TwinVault.xcodeproj/project.pbxproj` se ha tocado en casi todos los tramos (316 líneas); ya hubo un arreglo de IDs
  duplicados (`edc1ca6`).
- F1.1 depende de Core047, que aún no está aceptado en company-os.
- **Las pruebas abren los datos reales.** Al ser la app el anfitrión de las pruebas, cada ejecución arranca
  `TwinVaultApplication.init()` con `VaultPaths.applicationDefault()` (`~/Library/Application Support/TwinVault`, las
  reuniones reales de quien las ejecute) y `recoverInterruptedProcessing()`, que marca como «interrumpido» lo que se
  estuviera procesando. Además `AppModel.load()` reintenta borrados pendientes, escribe correos de asistentes y llama a
  `sendApprovedMeetingsToCore()` (hoy no envía porque el emisor está apagado). Es anterior a esta pila y no se ha
  tocado aquí: encargado a Codex el 16 dic (`codex/twinvault-pruebas-aisladas`, ver
  `~/dev/codex-prompts/2026-12-16-twinvault.md`). **No encender el emisor a Core antes de que eso esté resuelto.**

## Pins, huellas o migraciones

Ninguno cambiado. TwinVault no fija huella de Core; usa la copia de los casos de contrato descrita arriba.

## Siguiente paso

1. Codex revisa la pila (prioridad arriba).
2. Claude corrige en una rama nueva sobre la punta, sin reescribir las ramas existentes.
3. Emilio decide si entra en `main` de TwinVault.

## Decisiones pendientes de Emilio

- OK para `main` tras la revisión de Codex.
- Tarea aparte para que las pruebas no abran la carpeta real de TwinVault.
- Encender el envío a Core (aparte: datos reales, y depende de Core047 en el Air).
- Qué hacer con `claude/decisiones-f1`.
