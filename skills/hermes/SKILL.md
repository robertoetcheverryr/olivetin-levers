---
name: svc-levers
description: List, check, start and stop model services on a GPU host through its OliveTin API. Use to start or stop a model service or see what runs on a host.
---

# Service levers

`POST $OLIVETIN_URL/api/StartActionAndWait` with `Authorization: Bearer $OLIVETIN_KEY` (placeholders; keep the key secret).
Read `logEntry.output` and `logEntry.exitCode`. Non-zero means failed or refused: read the message, do not retry blindly.

| actionId | arguments | effect |
|---|---|---|
| `list` | none | services with state, shared flag, GPU, warnings |
| `svc_status` | `service` | one service |
| `svc_up` | `service` | start it; refused (naming the blocker) if a running service holds the same GPU |
| `svc_down` | `service` | stop it (`docker compose stop`) |
| `svc_refresh` | none | rescan folders and rewrite the entity dropdowns |

Nothing is stopped for you. If `svc_up` is refused, tell the user, and call `svc_down` on the blocker only if they agree. Use `list` first.

```bash
curl -sS -X POST "$OLIVETIN_URL/api/StartActionAndWait" \
  -H "Authorization: Bearer $OLIVETIN_KEY" -H "Content-Type: application/json" \
  -d '{"actionId":"svc_up","arguments":[{"name":"service","value":"SERVICE_NAME"}]}'
```

For `list` the body is `{"actionId":"list"}`; for `svc_status` and `svc_down` use the same body as above with that actionId.
