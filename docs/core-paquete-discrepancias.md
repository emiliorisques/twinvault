# Paquete para Core: discrepancias con el contrato y qué falta para encender

TwinVault, 6 dic 2026. Contrato `coos-communication-package/1` de Company OS (F1, migración 038, rama
`claude/f1-entrada-comunicaciones-6bc9a7`). F1 dejó escrito que la forma de los campos es su lectura del §2 y que
TwinVault debe alinearse o pedir cambios. Aquí está lo que no encaja. Donde no encaja, TwinVault no fuerza nada: deja
el campo vacío o no envía la reunión, y lo anota. Deciden Emilio y F1.

Código: el formato está en un solo archivo (`Sources/TwinVault/Domain/CoreCommunicationPackage.swift`), el montaje
desde la reunión en `CoreCommunicationPackageBuilder.swift` y el emisor en
`Sources/TwinVault/Persistence/CoreDeliverySender.swift`.

> **14 dic — qué ha cambiado.** F1 (rama `claude/twinvault-f1-encender`) añadió la página «Company OS»: conexión, llave y
> pase de Cloudflare se guardan en el Llavero desde la app. F1.1 (rama `claude/twinvault-f11-solo-resumen`, contrato 1.1,
> Core047) añade la elección al dar por buena. Donde la tabla de abajo contradiga este apartado, manda este apartado.

## «Solo el resumen» (regla R15, contrato 1.1)

Al dar por buena una reunión, Emilio elige cada vez:

| Elección | Qué pasa |
|---|---|
| **Dar por buena y enviar el resumen…** | Enseña exactamente qué se envía. Exige «Avisé de que se grababa». Va con el contrato 1.1. |
| **Dar por buena sin enviar** | Se queda en el Mac (`MeetingApproval.coreChoice = keepLocal`). Más tarde se puede pulsar «Enviar el resumen…». |
| Completa | No existe todavía (F1.2, cifrada). |

Qué sale: título, fecha, duración, idioma y modelo de transcripción; correos de los asistentes; resumen corto, quién lo
escribió y con qué modelo; hasta 8 temas (los títulos `## ` del acta, sin los genéricos); y las tareas (qué, quién según
se dijo, plazo con sus palabras). Además, la huella de la transcripción revisada y los avisos de procesado.

Qué no sale nunca: el acta, las citas, la transcripción y el audio. Las etiquetas «micro-…» y «llamada-…» tampoco: la
tarea va sin persona.

Reglas:

- **Solo se envía lo elegido.** Una aprobación anterior a la elección (`coreChoice` vacío) ya no se envía sola: la app
  solo pasa al emisor las reuniones con «Solo el resumen». El botón de Inicio da por buena sin enviar.
- Cambiar después a «sin enviar» una reunión que Core ya tiene no la retira de Core. La pantalla lo dice y conserva la
  versión que sustituir si más adelante se vuelve a enviar.
- Sin borrador del modelo local, valen las notas de Emilio si caben (origen `owner`).
- Reuniones de hace más de 3 años: no se envían (Core las rechaza).
- Mientras no se haya preparado el paquete, «No enviar» deshace la elección. Si hubo un intento sin respuesta guardada, la
  pantalla dice que puede que Company OS la tenga, nunca que no se envió.
- Si Core rechaza el correo del dueño o la conexión, el paquete se vuelve a preparar con lo que esté guardado en ese momento.
- Las etiquetas de voz se cambian por «alguien» en el resumen, los temas y las tareas, antes de enseñarlos y de enviarlos.
- El interruptor se guarda con otro nombre (`CoreDelivery.sendsChosenSummaries`): una versión anterior de TwinVault lo ve
  apagado y no puede enviar lo que aquí se decidió no enviar.
- El paquete 1.0 no cambia ni un byte. La copia de los casos 1.1 de Core está en
  `Tests/Fixtures/coos-communication-package-1.1/`.

Esto cierra D1 (va el resumen corto, nunca el acta), D4 (van las tareas, sin asignar) y D13 (el pase va en el Llavero).
D3 sigue igual: la empresa la deduce Core de los asistentes. D18 sigue valiendo para el paquete 1.0.

## Paridad (lo que sí encaja)

- Huella `rfc8785-zeroed-integrity-field-v1`: Swift reproduce byte a byte los bytes canónicos de Core para
  `valid.json` y las huellas de todos los fixtures (`b209a2a8…`, `a8e0a67e…`).
- El codificador Swift reproduce `valid.json` exacto. Cada fixture recibe la respuesta que espera `cases.json`:
  `schema_invalid` en `invalid-schema`, `transcript-included` y `revoke-mode`; `quote_invalid` en `invalid-semantic`;
  `digest_mismatch` en `invalid-digest`.
- TwinVault repite las capas 1 a 3 de Core antes de enviar. Así no envía nada que Core tenga que rechazar.

## Discrepancias y propuestas

| # | Qué | Qué hace TwinVault ahora | Propuesta (decide) |
|---|---|---|---|
| D1 | **Acta / resumen.** El contrato pide un resumen de 1 a 6 líneas y como mucho 1200 caracteres. El resumen de Granola de las importadas es largo y no lo escribió el dueño. Desde la Fase 1 de mejoras (10 dic) TwinVault tiene además un borrador de resumen local (`Meeting.summaryDraft`: acta, «resumen para Core» de 1 a 6 líneas y compromisos con cita literal), que «Dar por buena» firma. | Solo se envían las notas del dueño, y solo si ya caben (1 a 6 líneas, ≤ 1200). No se recortan ni se reescriben. Si no caben, el paquete va sin resumen. **El borrador local (`summaryDraft`) no entra en el paquete**, ni su acta, ni su resumen para Core, ni sus compromisos, ni el modelo que lo escribió (D18). | **Abierto.** Que el `coreSummary` del borrador (o sus compromisos) vaya a Core como acta es una decisión de producto **y** un cambio del contrato con Core (origen del resumen, modelo local, compromisos con cita), no un ajuste de TwinVault. Hasta decidirlo, no se envía. Nada va a una IA externa. **Emilio / F1** |
| D2 | **Aviso de grabación.** Si `recording_notice` es `unknown`, Core no admite el resumen (`summary_not_admitted`). | Cada aprobación guarda si se avisó (`MeetingApproval.recordingNotified`), y el paquete usa ese valor. Las aprobaciones antiguas, que no tienen el campo, van como `unknown` y sin resumen. | Hecho y decidido.<br>• Fase 1, 10 dic: la casilla «Avisé de que se grababa» está en la barra de «Dar por buena», empieza desmarcada y su valor es el que guarda la aprobación.<br>• 11 dic, decisión de Emilio («quitar»): se elimina el ajuste global `CoreDelivery.recordingNoticeAlwaysGiven`. El aviso se confirma en cada reunión. |
| D3 | **Empresa.** Emilio decidió que vaya la empresa. El contrato no tiene ese campo (§3.1: `relationships` no entra en v1). Core la deduce de los asistentes enlazados (§9.4). | No envía empresa ni dominio. | Dejarlo así: Core decide con sus vínculos persona-empresa. Si hace falta una pista, añadir `company_domain_hint` en una 1.1. **F1 / Emilio** |
| D4 | **Tareas.** TwinVault no tiene lista de tareas. Los «próximos pasos» de Granola no dicen de quién es cada tarea, y un compromiso `theirs` necesita el asistente que lo debe. | El constructor acepta compromisos (`CoreCommitmentDraft`), pero la app aún no le pasa ninguno. Un `theirs` sin asistente conocido no se envía. | Lista de tareas en la reunión, de quién y para cuándo, revisada al darla por buena. **Emilio** |
| D5 | **Un solo `transcript_ref` con dos canales.** Una reunión con micrófono y audio del sistema tiene dos transcripciones, y cada una tiene su certificación. | Referencia compuesta y estable. Huella = SHA-256 de `twinvault-composite-transcript-v1` más las huellas certificadas por canal, en orden. Los ids se derivan de los reales. Versión = la mayor. Revisión = la suma. Con un solo canal se envía la certificación tal cual. | Aceptar la compuesta documentada en el contrato, o `transcript_refs[]` en una 1.1. **F1** |
| D6 | **Reunión solo con notas.** Se puede dar por buena sin transcripción, pero el contrato exige `transcript_ref` y revisión atestada. | No se envía: queda «rechazada» en local con `local_no_certified_transcript`, visible en la reunión. | Que Core admita reuniones sin transcripción (`transcript_ref` nulo con `health_check.status = not_run`), o no ofrecer Core en esas reuniones. **F1 / Emilio** |
| D7 | **Asistentes.** TwinVault no sabe qué nombre corresponde a cada correo, ni quién organiza. | El dueño va como `owner` y los demás correos del calendario como `attendee`, sin `display_name`. Las personas confirmadas sin correo no se envían. | Suficiente para v1: Core resuelve por correo. Más adelante se podría añadir el nombre cuando la invitación lo traiga junto al correo. **Emilio** |
| D8 | **Hechos.** Necesitan una cita literal de la transcripción. El catálogo es provisional. | No se envían hechos. | Decidir si una cita de ≤ 200 caracteres es aceptable frente a «nunca la transcripción», y confirmar el catálogo. **Emilio / F1** |
| D9 | **Nulo frente a ausente.** Dan huellas distintas. Los fixtures escriben `due_on: null` y omiten los demás opcionales. | La misma política que los fixtures: un opcional sin valor se omite, salvo `due_on`, que siempre se escribe. Cada lado calcula la huella sobre lo enviado, así que no hay conflicto. | Dejar escrita la convención en el contrato. **F1** |
| D10 | **Health check.** El contrato espera un análisis de salud con política y hallazgos. TwinVault tiene avisos de procesamiento. | Sin avisos: `passed`. Con avisos: `passed_with_warnings`, con un hallazgo `twinvault_<tipo>` por tipo y `accepted_for_publication = true`, porque el dueño la dio por buena viéndolos. `policy_version = twinvault-hc-1`. | Confirmar que esa lectura vale. **F1** |
| D11 | **`calendar_uid_sha256` e idioma.** TwinVault no guarda el id del evento de calendario. | Sin `calendar_uid_sha256`. El idioma es el más frecuente en los fragmentos revisados (`es`, `en`…). | Guardar el UID del evento al grabar, si F1 lo quiere para deduplicar. **F1** |
| D12 | **Volver a dar por buena tras un cambio.** No hay `GET` del recibo ni de la cabeza (§5). | Si Core ya tiene la reunión, el paquete nuevo hace `supersede` del `publication_id` guardado. Si el recibo anterior se perdió, Core responde 409 `conversation_exists` o `stale_head`, o un recibo dice `superseded`: la reunión queda «por conciliar» (`.reconcile`), con el motivo visible y **sin** botón, porque un paquete nuevo sin la cabeza vigente no concilia nada. Solo un recibo `withdrawn` ofrece «Volver a enviar», que hace `supersede` explícito de esa publicación. | Un contrato de conciliación: que el 409 de Core incluya el `publication_id` de la cabeza, o un `GET` de la cabeza de la conversación para la conexión. Sin eso, conciliar es manual en Core. **F1 / Emilio** |
| D13 | **Cloudflare Access.** El §5 lleva también `CF-Access-Client-Id/Secret`, que se configuran «en la ventana, no ahora» (§6.5). | No se envían. | Añadirlas en el Llavero y en el emisor cuando exista el service token. **Emilio** |
| D15 | **Qué cubre la aprobación.** La aprobación guarda dos huellas: la del contenido revisado y la del contenido publicable (correos normalizados, participantes y personas). Desde la Fase 1 de mejoras, si hay borrador de resumen, la primera incluye su acta y la segunda su resumen para Core, sus compromisos y el modelo (sin borrador, las huellas son las de antes, byte a byte). | El paquete solo sale de lo que cubren esas huellas: título, notas, la transcripción certificada, los avisos y los correos, más la configuración de la conexión. Si alguno cambia, la reunión vuelve a revisión y no se envía. Fuera de las huellas quedan las fechas de inicio y fin y el canal de cada grabación: son técnicos y no cambian tras grabar. Una aprobación antigua, sin la huella publicable, no se envía hasta volver a darla por buena. La aprobación certifica **más** de lo que viaja (el borrador de resumen): cambiar el borrador tras aprobar devuelve la reunión a revisión y no se envía hasta volver a darla por buena, aunque el paquete saldría igual. La huella certificada de la transcripción (`TranscriptReviewAttestation`) no ha cambiado de entradas. | Nada que decidir, salvo que F1 quiera las fechas dentro de la huella. **—** |
| D14 | **Estados `rejected` y `reconcile`.** Son nuevos en `MeetingApproval.CoreDelivery`. | Una versión anterior de TwinVault no sabría leer esas reuniones. | Solo importa si se vuelve a una versión anterior. Nada que hacer. |
| D18 | **Campos de la reunión posteriores al formato** (mejoras y eco, 10 dic). | El contenido del paquete es exactamente el de antes, fijado por los fixtures de Core: asistentes (dueño y correos válidos del calendario); captura, idioma, `model_code` y avisos de procesado; resumen solo de las notas del dueño en las condiciones de D1/D2; compromisos solo si se le pasan (la app no pasa ninguno); de la transcripción, solo la huella certificada; sin empresa y sin audio. **No entran**: `summaryDraft` (D1), `voiceNamingDecisions` («No es una voz», «Ahora no», «Son distintas»: decisiones locales de nombrado), `calendarEvent`, los embeddings de voz y las huellas de voz (`voiceprints`: biométricas, viven en su propia tabla y el constructor nunca las ve; **nunca** van a Core), traducciones y cachés. El aviso de procesado `summaryUnavailable` (no se pudo escribir el borrador local) tampoco se envía como hallazgo: habla de una máquina local, no de la transcripción certificada, y antes de las mejoras no existía, así que el paquete de una misma reunión no cambia. La prueba `testNewLocalFieldsDoNotEnterThePackage` comprueba que la misma reunión con y sin borrador y decisiones de voz da los mismos bytes y la misma huella. Los fixtures de Core no cambian. | Nada que decidir ahora. Cualquier campo nuevo que deba ir a Core es un cambio del contrato con F1. **—** |
| D16 | **Enteros sin límite.** Python acepta enteros de cualquier tamaño (hasta 4300 cifras); Swift tenía `Int64`. | Los enteros fuera de `Int64` se guardan exactos como texto: la huella y la capa 1 los tratan como Python, y la única regla que compara dos enteros (`locator.end_ms < start_ms`) los compara exactos. Solo el modelo tipado los recorta. Más de 4300 cifras: JSON inválido, como en Python. | Endurecer el contrato: `maximum` en `start_ms`, `end_ms`, `transcript_version` y `content_revision` (p. ej. 2^53−1). Además la columna de PostgreSQL probablemente no admite más que `bigint`. **F1** |
| D17 | **`approval.subject` como UUID.** Core lo comprueba con `uuid.UUID(texto)`, que admite `urn:uuid:`, llaves, sin guiones, `0x`, signo `+`, espacios, guiones bajos y cifras Unicode. | `CoreText.isPythonUUID` reproduce esa función (casos comprobados con Python 3.14). TwinVault siempre escribe la forma 8-4-4-4-12 en minúsculas. | Endurecer el contrato: patrón 8-4-4-4-12 en el esquema para `subject` cuando `authority = coos-source-connection`. **F1** |

## Qué falta para encender (con OK de Emilio)

1. Core: la entrega que lleve la 047 y la página Preferencias › Fuentes, con la entrada encendida
   (`COOS_WEB_COMMS_INTAKE=1`) y la tarea diaria `comms-tick`.
2. Cloudflare: el pase de máquina para la ruta de entrada (`entrada-comunicaciones-core-diseno.md` §6.5).
3. En Preferencias › Fuentes, conectar el Mac. La llave se enseña una sola vez.
4. En TwinVault › Company OS, pegar la dirección, el número de conexión, la llave y el pase. «Comprobar» no envía
   ninguna reunión. Después, encender el envío.
5. Primera prueba con una sola reunión. Para apagar, el mismo interruptor.

Ya no hacen falta comandos de Terminal.

## Cómo se comporta el emisor

- Está apagado salvo que `CoreDelivery.enabled` sea verdadero y existan URL (https, o loopback en pruebas), conexión,
  correo del dueño, instalación y una llave con el formato `coos_ci`. Apagado no lee la base ni el Llavero, y no escribe
  nada.
- Se ejecuta al abrir la app y después de cada «Dar por buena» que sale bien. Recorre la cola
  `Meeting.awaitingCoreDelivery`, de la más antigua a la más nueva.
- Se salta las reuniones que no deben salir ahora (`CoreDeliveryHold`, derivado del borrado en dos fases):
  - un borrado en marcha (`deletingMeetingIDs`), una reunión ya borrada en esta sesión (`deletedMeetingIDs`) o con
    trabajo que no terminó al vencer el plazo de un borrado (`lingeringWorkMeetingIDs`);
  - cualquier plan de borrado duradero para esa reunión en el registro de limpieza, sea cual sea su estado:
    `prepared` (el borrado empezó, o la app se cerró a medias y la recuperación aún no ha decidido), `committed`
    (salió de la base; una reunión guardada con ese id es una reimportación pendiente de recuperar) o `held`
    (archivos que el dueño debe revisar);
  - si el registro de limpieza no se puede leer, no se sabe qué planes hay: no sale ninguna reunión.
- Lo comprueba antes de cada reunión, otra vez justo antes del envío (relee la reunión: si ya no está, o su
  aprobación o su paquete cambiaron, no sale) y antes de cada reintento. Queda una ventana inevitable: si el borrado
  empieza con el POST ya en vuelo, Core puede recibirla; TwinVault no anota nada y la retirada se hace en Company OS.
- Las escrituras de entrega (paquete congelado, recibo, rechazo) nunca resucitan una reunión: se hacen con
  `updateMeeting`, que exige que la fila exista en la misma transacción (`meetingNotFound` si no), y dentro de esa
  transacción se vuelve a mirar el plan de borrado duradero. Un borrado escribe su plan antes de tocar la base, así que
  el recibo o entra antes del plan (y el borrado lo elimina con la fila) o se rechaza.
- Vuelve a leer cada reunión de la base antes de montar el paquete. Solo escribe los campos de entrega de la
  aprobación, con `MeetingRepository.updateMeeting` (una transacción), y solo si la aprobación guardada sigue siendo la misma (fecha y las dos huellas) y
  sigue vigente. Si la reunión cambió o se volvió a dar por buena mientras esperaba a Core, no marca nada y la deja a
  la aprobación nueva. Un guardado de la interfaz con una copia anterior conserva lo que el emisor anotó para esa
  misma aprobación (`keepingCoreDelivery`), también al crear una persona desde la reunión: persona y reunión se
  guardan en una sola transacción (`save(_:andUpdateMeeting:_:)`) y la fusión se hace dentro.
- Una petición de envío que llega mientras ya hay un drenaje en marcha («Volver a enviar», otra aprobación) no se
  pierde: el drenaje da una vuelta más al terminar (`CoalescingRunner`).
- Monta el paquete una sola vez y lo guarda congelado en la aprobación antes del primer envío. Los reintentos mandan
  los mismos bytes con la misma `Idempotency-Key`, así que Core responde 200 con el mismo recibo (idempotencia por
  huella).
- `.sent` solo con un recibo 200 o 201 cuyo `manifest_sha256` y `conversation_id` son los de ese paquete y con
  `state = current`. Con `withdrawn` o `superseded` queda «por conciliar». Otro estado para la cola sin marcar nada.
- No sigue redirecciones: ni el cuerpo ni la llave salen hacia otra dirección. Una respuesta 3xx para la cola
  (`redirected`).
- Sin respuesta, timeout, 408 o 5xx: hasta 5 intentos con espera de 2, 4, 8 y 16 s. Después la reunión queda pendiente
  para la próxima vez.
- Los 4xx se clasifican por el código de Core (`CoreIntakeAnswer`):
  - Contenido rechazado (capas 1 a 3, p. ej. `schema_invalid`, `quote_invalid`, `summary_not_admitted`): `.rejected`,
    visible («Company OS no aceptó su contenido (código). Corrige la reunión y vuelve a darla por buena»). Ese mismo
    paquete no se reenvía.
  - Llave, instalación o configuración (401, `owner_not_participant`, `installation_mismatch`, `source_mismatch`,
    `approval_mismatch`, `comms_forbidden`, `policy_*`…): para la cola; la reunión sigue pendiente y sale cuando se
    arregla.
  - Otra versión en Core (`stale_head`, `conversation_exists`, otro 409): «por conciliar», sin botón (D12). La cola
    sigue con las demás.
  - Estado de Core cambiando (409 `comms_state_changed`, 503 `comms_busy`): se reenvían los mismos bytes con la misma
    clave, con esperas crecientes; si sigue igual, para la cola (`retryLater`) y la reunión sigue pendiente con su
    paquete.
  - Defecto de TwinVault (413, 415, `idempotency_header_mismatch`, `manifest_reused`, `idempotency_conflict`, un 4xx
    desconocido): para la cola, la reunión sigue pendiente con el motivo visible y el paquete guardado. «Volver a
    enviar» monta uno nuevo, salvo con `idempotency_conflict` (misma clave y otro cuerpo): ahí no hay botón, para no
    taparlo con una clave nueva.
- 404 `comms_not_found` (conexión inexistente o cerrada) y 503 `comms_not_installed`: configuración, sin reintentos.
- 404 sin ese código (entrada apagada) y 429 (límite): para la cola sin marcar nada.
- La llave solo está en el Llavero. No va a archivos, a la base ni a logs. Se prueba que no llega a la reunión guardada.

## No hecho

- Prueba opcional contra la 038 real en el PostgreSQL desechable de F1: no es fácil, porque haría falta levantar el
  Core de Python con su clúster. Las pruebas usan un servidor HTTP falso en 127.0.0.1 que valida cada paquete con la
  copia Swift de las capas 1 a 3.
- «Completa» (F1.2): transcripción cifrada. Necesita su propio diseño.
- Asignar una tarea a una persona de Company OS: va con el nombre que se dijo y se asigna allí.
