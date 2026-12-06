# coos-communication-package/1 — copia versionada de los fixtures de Core

Copia literal, solo lectura, de `contracts/` del repositorio de Company OS (rama
`claude/f1-entrada-comunicaciones-6bc9a7`, último commit que tocó `contracts/`: `f5b8e806`, copiado el 6 dic 2026).
No se editan aquí: si Core cambia el contrato, se vuelve a copiar y las pruebas de paridad dicen qué rompe.

- `coos-communication-package-1.schema.json`: el JSON Schema (capa 1).
- `cases.json`: qué espera Core de cada fixture (estado, código y huella).
- `valid.json`, `invalid-*.json`, `revoke-mode.json`, `transcript-included.json`: los fixtures.
- `valid.canonical-zeroed.bin` (único archivo generado aquí): los bytes canónicos de `valid.json` con los dos campos de
  huella a ceros, escritos con la misma regla que `comms_intake.canonical_bytes` de Core
  (`json.dumps(sort_keys=True, separators=(',', ':'), ensure_ascii=False)`, Python del sistema, sin dependencias).
  Su SHA-256 es la huella del vector: `b209a2a8…f815`.

SHA-256 de la copia:

```
b37894f868183aab8d7e72d24363af961b2bd99bf35aae9195376681347b178c  cases.json
0b847f75ca6a0cb8219d25d7267d283d7cea8a940e7f48cf5526ec774126b5f9  coos-communication-package-1.schema.json
e05f67a74679ff663f4c746dea68a869ead2e6cade8605210bb3216d77916941  invalid-digest.json
936896bfa45e6647ada1bb9dafb8f1a700548ee7d1d06638ecb0d76aa07c74c2  invalid-schema.json
4b4843d51e52089edeee1b7ad934dd5fe66e2fb21e929c6ea9c592f9728528b0  invalid-semantic.json
4286a6ac8695f84f9e5125ec59d9c06aed56af0c8109443e10e3bf3254807c14  revoke-mode.json
0ffa4690cc224f6f69389133a0a8ded85b2e00a802d803de55fd9b035aa247cf  transcript-included.json
2d77e63ecf397f1acdeb8e78056c6f61261f1779fb9fd3274c226bd3a697766b  valid.json
```
