---
name: svc-levers
description: List, check, start and stop model services on a GPU host through its OliveTin API. Use to start or stop a model service or see what runs on a host.
---

# Service levers

`POST $OLIVETIN_URL/api/StartActionAndWait` with `Authorization: Bearer $OLIVETIN_KEY` (placeholders; keep the key secret).
Read `logEntry.output` and `logEntry.exitCode`. Non-zero means failed or refused: read the message, do not retry blindly.

| actionId | arguments | effect |
|---|---|---|
| `list` | none | services with state, shared flag, GPU, live hold count/expiry, warnings |
| `svc_status` | `service` | one service |
| `svc_up` | `service` | acquire: starts if stopped, then (or if already running, only) adds a hold; returns `hold <id>` as the first line of `logEntry.output`; refused (naming blockers) if a running service holds the same GPU |
| `svc_renew` | `service`, `hold` | extend your hold |
| `svc_release` | `service`, `hold` | remove your hold; stops nothing |
| `svc_down` | `service` | stop it; refused while any live hold exists |
| `svc_refresh` | none | rescan folders and rewrite the entity dropdowns |

The acquire/renew/release loop — this is the whole etiquette:

1. `svc_up SERVICE` → first line of `logEntry.output` is `hold <16hex>`; remember it. exit 0 means the container STARTED, not that the model is LOADED: before the first real call, poll the service's health endpoint or retry a cheap request with a short wait — a big model can take minutes to load and a hold does not speed it up.
2. `svc_renew SERVICE HOLD` **before every round of calls** you make to the service. Renewal follows usage, never a clock: a batch of inferences is a round, a long thinking stretch is not.
3. Finished: `svc_release SERVICE HOLD`. The service stays up warm — releasing never stops anything, and nothing gets brought down except to free its GPU for something else you actually need.
4. `svc_down` refuses while other conversations hold the service. The refusal names how many and when the earliest one expires (later holders can renew past that): wait, ask the user, or if a holder crashed, let the user force-stop (that power is theirs alone).
5. A `renew` that fails (expired/unknown) means you no longer hold it — `svc_up` again to re-acquire; never assume residency. A hold can never outlive ~6h: renewals stop pushing its expiry past that, and an idle hold expires first — either way, re-acquire deliberately. And a succeeding `renew` proves the hold lives, not the service: if the model stops answering, someone stopped it — treat your hold as spent, and re-acquire once it is back.
6. If `svc_up` is refused on a GPU conflict, tell the user which service blocks and what it costs to stop it; call `svc_down` on the blocker only if they agree or you hold it yourself (release first).
7. Sequing several services: pick an order with as few GPU swaps as possible, and when free to choose, end on the one most likely to be reused.
8. If `svc_up` fails, or a service is not running (`svc_status` says stopped right after a successful `svc_up`), report the message to the user and stop — do not retry in a loop.
9. If a service fails for lack of GPU memory even though `svc_up` was accepted, report it to the user and stop: the holder can be a container or process outside the service folders, which no lever sees.

Nothing is ever stopped for you, and a human's own containers outrank all of this: a folder started outside the levers simply appears as a running blocker, annotated `not under the levers` — ask the user, do not investigate or stop it yourself.

```bash
curl -sS -X POST "$OLIVETIN_URL/api/StartActionAndWait" \
  -H "Authorization: Bearer $OLIVETIN_KEY" -H "Content-Type: application/json" \
  -d '{"actionId":"svc_up","arguments":[{"name":"service","value":"SERVICE_NAME"}]}'
```

For `list` the body is `{"actionId":"list"}`; for `svc_status`/`svc_down` use the same body with that actionId; for `svc_renew`/`svc_release` add `{"name":"hold","value":"HOLD_ID"}` to the arguments list.
