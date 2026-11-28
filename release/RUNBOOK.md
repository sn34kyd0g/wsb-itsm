<!-- ai-generated: 80% - an assistant (Claude) drafted this runbook from deploy.sh (rollback() and the exit trap) and the course's checkpoint postmortem (ITSM-45); I ran every docker command in it on my own stack before I committed it, and cut what I would not trust in a hurry -->
# Release runbook: switch the last change off first

This is the runbook of the canary release (`deploy.sh`, `release/compose.yml`). It exists because of ITSM-45 in the
Lab 4 postmortem (the course's checkpoint postmortem): "Write the 'switch the last flags off first' step into the
checkout runbook". In that incident three flags were switched on together at 00:45:35. The on-call acknowledged at
00:49:26, spent the next two and a half minutes reading Prometheus to match three symptoms to three flags, and
switched the first flag off at 00:52:01. Here the last change is the candidate's share of the traffic, and the rule
is the same: undo it first, understand it afterwards.

## 1. Stop the script

Ctrl-C in the terminal where `deploy.sh` runs (or `kill <pid>`). A script that is still running can move the weights
again after you. Its exit trap (`on_exit` in `deploy.sh`) puts Caddy back to 100/0 by itself and writes the record.
If the script is already gone (SIGKILL, out of memory) no trap ran: Caddy keeps the weights of the last step.

## 2. Put the stable build back, whether or not the trap did

From the repository root:

    docker compose -f release/compose.yml exec -T edge curl -sS --fail-with-body -X POST -H "Content-Type: text/caddyfile" --data-binary "@/etc/caddy/Caddyfile" http://127.0.0.1:2019/load

The Caddyfile in the edge container is the stack's own, and it starts at `weighted_round_robin 100 0`: stable 100,
candidate 0. This is the same call as `set_weights 100 0` in `deploy.sh` (same endpoint, same content type, same
text), and it is harmless to repeat. No output means Caddy took it; error text means it did not, so run it again.

- One call. Never go through `0 0`: with every weight at 0 Caddy 2.11.4 answers no request at all (R-06).
- Do not run `docker compose down` and do not recreate `svcdesk-canary`: the candidate keeps running at weight 0,
  and its logs and metrics are the evidence for step 4.

## 3. Confirm it

    docker compose -f release/compose.yml exec -T edge sh -c "curl -sS http://127.0.0.1:2019/config/ | grep -o 'weights[^]]*]'"

It must print `weights":[100,0]`. Then check that the stable build answers:

    docker compose -f release/compose.yml exec -T edge curl -sS -o /dev/null -w "%{http_code}" "http://127.0.0.1:8080/kb/search?q=itsmlab"

It must print `200`.

## 4. Only then find out why

- `docker compose -f release/compose.yml logs svcdesk-canary`: what the candidate said.
- The record of the run that put it there: `changes/<UTC>-rc.<n>/run.log` (what the gate saw, look by look) and
  `run.json` (the outcome and the actions taken).
- Prometheus on port 9090 (or `$PROMETHEUS_PORT`): `track="canary"` against `track="stable"` for `/kb/search`.

## Drill

Do it once before you need it, on a stack that is not serving anyone:

1. `docker compose -f release/compose.yml up -d --wait`
2. Put 90/10 in place by hand:

       docker compose -f release/compose.yml exec -T edge sh -c "sed 's/weighted_round_robin 100 0/weighted_round_robin 90 10/' /etc/caddy/Caddyfile | curl -sS --fail-with-body -X POST -H 'Content-Type: text/caddyfile' --data-binary @- http://127.0.0.1:2019/load"

3. The first command of step 3 must print `weights":[90,10]`.
4. Run step 2, then both commands of step 3: they must print `weights":[100,0]` and `200`.
5. `docker compose -f release/compose.yml down -v`
