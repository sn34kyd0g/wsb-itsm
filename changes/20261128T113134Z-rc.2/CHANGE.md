---
lab6_change:
  id: CHG-20261128T113134Z
  candidate: "itsmlab.local/lab6-candidate:09a8085a8446"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Caddy's weights go back to 100/0 in one admin API call (never through 0 0); the stable build runs throughout and serves every request meanwhile; the candidate container stays at weight 0 for inspection"
  started: 2026-11-28T11:31:34Z
  finished: 2026-11-28T11:32:41Z
  outcome: promoted
  reason: "all 2 steps passed; the last look: n=378.8 5xx=0.0 slow=0.0 canary share=0.499 over 15 s (weight predicts 0.50)"
  actions:
    - {at: 2026-11-28T11:31:34Z, action: "set weights 100/0 (the stable build serves every request while the canary is replaced)", autonomy: closed-loop}
    - {at: 2026-11-28T11:31:35Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T11:31:35Z, action: "set weights 90/10 (step 1 of 2)", autonomy: closed-loop}
    - {at: 2026-11-28T11:31:45Z, action: "read the canary's SLIs from Prometheus every 5 s in step 1: searches, 5xx and searches slower than 0.4 s since the step began, and its share of all searches over the last 15 s", autonomy: read-only}
    - {at: 2026-11-28T11:32:21Z, action: "set weights 50/50 (step 2 of 2)", autonomy: closed-loop}
    - {at: 2026-11-28T11:32:31Z, action: "read the canary's SLIs from Prometheus every 5 s in step 2: searches, 5xx and searches slower than 0.4 s since the step began, and its share of all searches over the last 15 s", autonomy: read-only}
    - {at: 2026-11-28T11:32:41Z, action: "set weights 0/100 (promote: the candidate serves every request)", autonomy: closed-loop}
---
# Change record

## Why this change type

I classify an unattended release through this gate as a **standard** change, for four reasons. It is
pre-authorised: the procedure is deploy.sh and deploy.config.yaml, both in git and reviewed before any release runs;
nobody decides per release, the gate does, against thresholds fixed in the file (a step fails above 5 % bad
answers on availability or 10 % answers slower than 0.4 s, and it needs at least 150 canary
searches to pass). It is well understood: a bad candidate fails in one of three ways - 5xx answers, slow answers, or a
hang whose searches stop arriving - and the gate has a rule for each, plus rules for no data and for a Prometheus that
does not answer, so every path ends with the stable build serving everything or the candidate serving everything. It
is low risk because the worst case is bounded before the run: only 10 % of the searches reach the
candidate in the first step, and the gate reacts within seconds, so a bad candidate costs tens of failed searches
against the ceiling of 150. And it is reversible: only svcdesk-canary and Caddy's weights change, the stable build
keeps running, and the rollback is one admin API call.

It would be a **normal** change instead if the candidate changed something the gate cannot see or undo (a data
migration, a write to kb-index, an API that clients depend on); if the gate, its thresholds or the plan changed in the
same release; if the stable build were unhealthy, so that there is no safe place to go back to; or if the first step
were above 20 %, where a hang alone could cost more than the ceiling. An **emergency** change would shorten the plan;
this procedure never does.

## Risk and what bounds it

For users the risk while this runs is failed searches: the candidate answers 5xx, answers slower than the client waits,
or stops answering. The cost is bounded by failures ~ c + R x w x q x D, with R = 40 searches a second, w = 10 %
in the first step, q the share of the canary's searches that fail, D the reaction time (a scrape, a look, the window the
gate needs, for a stall a second look that confirms it, the admin call), and c the bad searches the gate must see before it may decide: 8 for availability
and 15 for latency, which is what each threshold means at 150 searches, so that one unlucky early
look cannot roll back the honest candidate (a stall is asked for twice for the same reason). Four things stop a run: a bad share above its threshold; a canary whose
searches arrive at less than 50 % of the rate its weight predicts over the last 15 s at two looks in a row, after it has answered
at least 20 (the hang); no data (an empty answer, or fewer than 20 canary searches counted 20 s into a step), or no Prometheus; and the script's own deadline (150 s, with a reserve kept for the rollback). If the script itself
fails after it touched the stack, an exit trap puts Caddy back to 100/0, or reports the promotion if the candidate
already serves everything, so a run never ends half-way. What stays unbounded is a candidate that turns bad only after
it serves every request: no canary can see that.
