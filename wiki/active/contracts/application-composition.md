---
id: contracts.application-composition
kind: contract
status: active
owner: ecosystem
updated: 2026-12-14
code_refs:
  - build.zig
  - examples/ecosystem/build.zig
  - examples/ecosystem/src/ # optional UI/HTTP adapters and domain
  - examples/ecosystem/tests/main.zig
contract_refs:
  - docs/15-Zig应用生态统一概要设计.md
verified_by: []
supersedes: []
---

# Application composition contract

- The application composition root selects implementations and owns application lifecycle.
- zigui and portico are optional dependencies; neither framework imports the other.
- UI produces intents; HTTP/server/database/process adapters execute effects outside the view.
- Domain and application contracts do not expose UI contexts, database rows, secrets or native handles.
- A minimal UI application and a minimal HTTP application must build independently.

[Workshop seats](../../../examples/ecosystem/README.md) owns a single atomic reservation service.
Only this consumer imports both public modules. UI dispatch runs after drawing. HTTP conflicts return
409; release permits retry. A concurrent reservation clears an obsolete empty-seat error on refresh.
Shutdown discards pending UI intents and closes the loopback listener. Follow the [runtime contract](runtime.md) for cancellation and resource ownership.
Run `zig build test` in that directory for the UI, HTTP, shutdown and capacity cases.
