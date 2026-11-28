#!/usr/bin/env bash
# ai-generated: 70% - the course's skeleton; an assistant (Claude) wrote the gate, the fail-safe exit, the record text and the flag path from my slo.md, the course's flagd recipe and its own gate simulation; I reviewed them
#
# deploy.sh - a canary release that grades itself (Lab 6).
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# The candidate goes into svcdesk-canary at weight 0, then takes the steps of deploy.config.yaml. At every step the
# gate reads the canary's own numbers from Prometheus every few seconds and decides: roll back, wait, or go on. After
# the last step the candidate takes every request. The thresholds, the steps and the timeout come from
# deploy.config.yaml (R-11), where they are burn rates of the SLO in slo.md (R-09). The gate itself is the section
# "The gate" at the end of this file.
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed before it touched the stack.
#
# With RELEASE_STRATEGY=flag (Stretch 2, R-31; the course sets it for two extra runs) the same gate ramps a feature flag
# instead of the weights: the flag svcdesk-2-1 is turned off first, the candidate then takes every request - dark, every
# search on 2.0.0's path - and each step of flag.steps turns the flag on for a share of the searches. The gate reads
# only the searches that took the candidate's path (feature_flag_variant="on"). A rollback is the flag at 0 %, then
# the weights at 100/0; a promotion is the flag at 100 %.
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on the stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
case $RELEASE_STRATEGY in
  canary|flag) ;;
  *) echo "deploy.sh: RELEASE_STRATEGY is canary or flag, not '$RELEASE_STRATEGY'" >&2; exit 1 ;;
esac
FLAGD_URL=${FLAGD_URL:-http://flagd:8016}      # flag runs: where svcdesk asks for the flag (the stack's own address)
KNOB=weight                                    # what a step turns: Caddy's weight, or in a flag run the flag's share
[[ $RELEASE_STRATEGY == flag ]] && KNOB=flag
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
# The plan: the canary's weights (steps) or, in a flag run, the per cent of searches the flag turns on (flag.steps).
# STEP_WEIGHTS holds either; STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds.
FLAG_NAME=svcdesk-2-1
if [[ $RELEASE_STRATEGY == flag ]]; then
  FLAG_NAME=$(cfg flag.name)
  plan_path=flag.steps; plan_field=percent
else
  plan_path=steps; plan_field=weight
fi
mapfile -t STEP_WEIGHTS < <(yq ".lab6_deploy.${plan_path}[].${plan_field}" "$CONFIG_FILE")
mapfile -t step_durations < <(yq ".lab6_deploy.${plan_path}[].min_duration" "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.${plan_path} is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# --- flagd (Stretch 2, R-31) ------------------------------------------------------------------------------------------
# In a flag run the flag, not Caddy's weights, decides which searches take the candidate's path. flagd serves it from one
# file; set_flag_percent writes a new file with flagd's `fractional` and copies it into the container: the course's recipe
# (stretch/flagd/set-flag.sh), with the flag's name taken from deploy.config.yaml. svcdesk asks flagd on every search, so
# a new file takes effect on the next search after flagd has read it, about a second later.
#
# The chmod is not decoration. mktemp creates the file readable by its owner only, `docker compose cp` keeps the mode and
# the owner, and flagd runs as user 65532: it cannot open such a file, keeps the old flag, and (measured by the course
# with v0.17.0) stops watching the file for good. A second trap, confirmed against flagd v0.17.0: a file whose
# modification time, to the second, is not newer than the last one's is ignored whatever it says, and `docker compose cp`
# keeps the source's time. So the file is always written fresh, and two writes are never less than a second apart (the
# wait below). That is why flag_settled exists: a flag the script believes in but flagd has not taken is the one way this
# goes wrong without a sound.
FLAG_PERCENT=-1                              # what the script last put into flagd; -1 before the first time
FLAG_WRITE_S=0                               # the second in which the last file was written (see the wait below)
set_flag_percent() {
  local p=$1 f
  [[ $p =~ ^[0-9]+$ ]] && (( p <= 100 )) || die "set_flag_percent: '$p' is not a whole number from 0 to 100"
  # Two files stamped within the same second look alike to flagd, and the second one is lost: a fail-safe that fires right
  # after a step would leave the flag on. So a file is written only in a later second than the last one was, which makes
  # its time, to the second, newer. The wait is under a second, and none at all between steps.
  while (( $(now_s) <= FLAG_WRITE_S )); do sleep 0.1; done
  f=$(mktemp)
  jq -n --arg n "$FLAG_NAME" --argjson p "$p" '{flags: {($n): {state: "ENABLED", variants: {on: true, off: false},
    defaultVariant: "off", targeting: {fractional: [["on", $p], ["off", (100 - $p)]]}}}}' >"$f"
  chmod 644 "$f"
  FLAG_WRITE_S=$(now_s)
  if ! docker compose cp "$f" flagd:/etc/flagd/flags.json >/dev/null 2>&1; then
    rm -f "$f"
    log "set_flag_percent $p: docker compose cp into flagd failed"
    return 1
  fi
  rm -f "$f"
  FLAG_PERCENT=$p
  log "flag $FLAG_NAME on for $p % of searches"
}

# flag_probe: one evaluation of the flag, asked the way svcdesk asks (OFREP, a random targetingKey); prints true or false.
flag_probe() {
  local out v
  out=$(stack_curl -sS --max-time 2 -X POST -H 'Content-Type: application/json' \
          -d "{\"context\":{\"targetingKey\":\"deploy-sh-$RANDOM$RANDOM\"}}" \
          "${FLAGD_URL%/}/ofrep/v1/evaluate/flags/$FLAG_NAME" 2>/dev/null) || return 1
  # no `jq -e` here: it exits 1 for the value false, which is an answer. Anything but a boolean is none (as in svcdesk).
  v=$(jq -r 'if (.value | type) == "boolean" then (.value | tostring) else empty end' <<<"$out" 2>/dev/null) || return 1
  [[ $v == true || $v == false ]] || return 1
  printf '%s\n' "$v"
}

# flag_settled <true|false> [<n>]: flagd has read the new file once it answers <value> n times in a row (default 5), each
# time to a fresh random targetingKey. Five do where the old file could not have given <value> five times running: before
# the dark start the flag is on for everyone, so it never answers false five times in a row. They do not where it could.
# A flag still at 50 % answers true five times in a row about once in thirty tries, and then a promotion would go through
# with the flag at 50 %; so promotion asks for twenty, one chance in a million. Gives up after 15 s: the script then does
# not trust the flag.
flag_settled() {
  local want=$1 need=${2:-5} ok=0 v limit=$(( $(now_s) + 15 ))
  while (( $(now_s) < limit )); do
    v=$(flag_probe) || v=error
    if [[ $v == "$want" ]]; then ok=$(( ok + 1 )); else ok=0; fi
    (( ok >= need )) && return 0
    sleep 0.2
  done
  return 1
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                         # low | medium | high
ROLLBACK_PLAN="Caddy's weights go back to 100/0 in one admin API call (never through 0 0); the stable build runs throughout and serves every request meanwhile; the candidate container stays at weight 0 for inspection"
if [[ $RELEASE_STRATEGY == flag ]]; then
  ROLLBACK_PLAN="the flag $FLAG_NAME goes to 0 % in one file copy into flagd, which reads it within about a second, so every search takes 2.0.0's path again; then Caddy's weights go back to 100/0 in one admin API call (never through 0 0) and the stable build serves every request; the candidate container stays up for inspection"
fi

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
}

# record_body: the prose below the front matter, read by the lecturer (R-27). It is the same reasoning for every run
# and uses the numbers of this run's configuration (the variables of the gate section are set before it is called).
record_body() {
  cat <<EOT
# Change record

## Why this change type

I classify an unattended release through this gate as a **standard** change, for four reasons. It is
pre-authorised: the procedure is deploy.sh and deploy.config.yaml, both in git and reviewed before any release runs;
nobody decides per release, the gate does, against thresholds fixed in the file (a step fails above ${T_AV_PCT} % bad
answers on availability or ${T_LAT_PCT} % answers slower than ${LE} s, and it needs at least ${MIN_REQUESTS} canary
searches to pass). It is well understood: a bad candidate fails in one of three ways - 5xx answers, slow answers, or a
hang whose searches stop arriving - and the gate has a rule for each, plus rules for no data and for a Prometheus that
does not answer, so every path ends with the stable build serving everything or the candidate serving everything. It
is low risk because the worst case is bounded before the run: only ${STEP_WEIGHTS[0]} % of the searches reach the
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
or stops answering. The cost is bounded by failures ~ c + R x w x q x D, with R = 40 searches a second, w = ${STEP_WEIGHTS[0]} %
in the first step, q the share of the canary's searches that fail, D the reaction time (a scrape, a look, the window the
gate needs, for a stall a second look that confirms it, the admin call), and c the bad searches the gate must see before it may decide: ${MIN_BAD_AV} for availability
and ${MIN_BAD_LAT} for latency, which is what each threshold means at ${MIN_REQUESTS} searches, so that one unlucky early
look cannot roll back the honest candidate (a stall is asked for twice for the same reason). Four things stop a run: a bad share above its threshold; a canary whose
searches arrive at less than ${STARVE_PCT} % of the rate its weight predicts over the last ${RECENT_S} s at two looks in a row, after it has answered
at least ${STALL_SEEN} (the hang); no data (an empty answer, or fewer than ${STALL_SEEN} canary searches counted ${NO_DATA_S} s into a step), or no Prometheus; and the script's own deadline (${TIMEOUT_S} s, with a reserve kept for the rollback). If the script itself
fails after it touched the stack, an exit trap puts Caddy back to 100/0, or reports the promotion if the candidate
already serves everything, so a run never ends half-way. What stays unbounded is a candidate that turns bad only after
it serves every request: no canary can see that.
EOT
  if [[ $RELEASE_STRATEGY == flag ]]; then
    cat <<EOT

In this run (strategy: flag) the candidate serves every search from the start, dark: the flag ${FLAG_NAME} is off, so
every search takes 2.0.0's path inside it, and users see no difference. The steps (${STEP_WEIGHTS[*]} %) turn the flag on for
that share of the searches, and the gate judges only the searches that took the candidate's path (the series with
feature_flag_variant="on"), with the same thresholds, the same stall rule and the same no-data rule as for weights. So
the exposure in a step is the flag's share, as the weight was: the first step puts ${STEP_WEIGHTS[0]} % of the searches on
the candidate's path. The rollback is the flag at 0 % (one file copy into flagd, read within about a second) and then
the weights at 100/0; what a flag cannot undo is a candidate that is bad on its dark path too, which no flag run sees.
EOT
  fi
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

# --- fail-safe exit ---------------------------------------------------------------------------------------------------
# The script may only leave two routings: the stable build serving everything (exit 3) or the candidate serving
# everything (exit 0). If it dies after it touched the stack - a command failing under set -e, a die, a signal - this
# trap puts the routing in a state it can report, by what Caddy runs and not by what the script believed: with the
# candidate already serving everything the run is a promotion; in every other case Caddy goes back to 100/0 and the run
# is a rollback. Before the first change to the stack (STATE=untouched) it only reports: nothing needs undoing.
STATE=untouched

on_exit() {
  local rc=$? weights canary others i
  trap - EXIT
  set +e
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
    if [[ $STATE == touched && $RELEASE_STRATEGY == canary ]]; then
      log "fail-safe: the script had touched the stack; putting the routing in a state it can report"
      weights=$(weights_by_upstream 2>/dev/null)
      canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
      others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
      if [[ -n $weights ]] && (( ${canary:-0} > 0 && others == 0 )); then
        record_action closed-loop "fail-safe: the candidate already served every request when the script failed (status $rc)"
        write_record promoted "the script failed with status $rc after the candidate took every request: the routing says promoted"
        exit 0
      fi
      for i in 1 2 3; do
        set_weights 100 0 && break
        sleep 1
      done
      weights=$(weights_by_upstream 2>/dev/null)
      canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
      if [[ -n $weights ]] && (( ${canary:-1} == 0 )); then
        record_action closed-loop "fail-safe: set weights 100/0 (the script failed with status $rc)"
        write_record rolled-back "the script failed with status $rc after it touched the stack: the fail-safe rolled back to the stable build"
        exit 3
      fi
    fi
    if [[ $STATE == touched && $RELEASE_STRATEGY == flag ]]; then
      log "fail-safe: the script had touched the stack; putting the routing in a state it can report"
      weights=$(weights_by_upstream 2>/dev/null)
      canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
      others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
      # promoted only if flagd is seen to have taken the 100 %: the file may have gone in a moment before the failure
      if (( FLAG_PERCENT == 100 )) && [[ -n $weights ]] && (( ${canary:-0} > 0 && others == 0 )) && flag_settled true 20; then
        record_action closed-loop "fail-safe: the flag was already at 100 % and the candidate served every request when the script failed (status $rc)"
        write_record promoted "the script failed with status $rc after the flag went to 100 % with the candidate serving every request: the routing says promoted"
        exit 0
      fi
      for i in 1 2 3; do
        set_flag_percent 0 && break
        sleep 1
      done
      for i in 1 2 3; do
        set_weights 100 0 && break
        sleep 1
      done
      weights=$(weights_by_upstream 2>/dev/null)
      canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
      if [[ -n $weights ]] && (( ${canary:-1} == 0 )); then
        record_action closed-loop "fail-safe: set flag $FLAG_NAME to 0 % and weights 100/0 (the script failed with status $rc)"
        write_record rolled-back "the script failed with status $rc after it touched the stack: the fail-safe turned the flag off and put the stable build back"
        exit 3
      fi
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"

# =====================================================================================================================
# The gate
# =====================================================================================================================
# What it reads: the canary's own numbers from my Prometheus (R-05: job svcdesk, the target label track="canary"), for
# the search route. All numbers of one look are evaluated at the same instant, $look_at, one second in the past, and every
# window ends there and starts no earlier than the step (trap 4: a window longer than the step reads the time before
# it, and a share's numerator and denominator must come from the same scrape). The step's window grows with the step:
# from 10 s on it holds the two scrapes a range needs.
#
# What it decides, at every look of every step:
#   FAIL  availability  at least MIN_BAD_AV canary searches answered 5xx, and their share is above T_AV;
#   FAIL  latency       at least MIN_BAD_LAT slower than the SLO's threshold, and their share is above T_LAT;
#   FAIL  stalled       the canary's share of ALL searches over the last RECENT_S s is below half of what its weight
#                       predicts, at STALL_LOOKS looks in a row, and Prometheus has counted at least STALL_SEEN of its
#                       searches: they stopped arriving, as the hang's do (they are held and never observed, so no bad
#                       number ever appears, trap 2). One look is not enough, and neither is a canary that was never
#                       seen answering: a hang answers STALL_SEEN searches or more before it stops (R-30), a scrape
#                       that did not arrive reads like a stall, and the honest candidate must not pay for it;
#   FAIL  no data       no canary searches in Prometheus NO_DATA_S into a step (or fewer than STALL_SEEN, with a share
#                       below the stall line), or Prometheus unreadable at PROM_FAILS_MAX looks in a row: a gate that
#                       cannot see does not promote;
#   FAIL  patience      a step that cannot pass PATIENCE_S after its min_duration, or the deadline is near;
#   PASS  the step's min_duration is over, at least min_requests canary searches were counted, and none of the above
#         (a stall that is only suspected holds the step: it passes after the next look has cleared it).
# After the last step it promotes; every FAIL rolls back. The thresholds are burn rates of the SLO (R-09), computed
# from deploy.config.yaml here and nowhere else (R-11).

# ceil <expression>: the next whole number up (a rounding error such as 15.000000000000002 does not count).
ceil() { awk "BEGIN { y = ($1) - 1e-9; c = int(y); if (y > c) c++; print c }"; }
# fmt <expression> [<decimals>]: a number for the log.
fmt() { awk "BEGIN { printf \"%.${2:-1}f\", $1 }"; }

ROUTE=/kb/search
SEL_ALL="job=\"svcdesk\",http_route=\"$ROUTE\""
SEL_CANARY="$SEL_ALL,track=\"canary\""
# In a flag run the candidate serves every search, and only those that took its path (the flag on) are the ones to judge:
# the series with feature_flag_variant="on". The share below is theirs over all searches, and a flag at w % predicts w %.
[[ $RELEASE_STRATEGY == flag ]] && SEL_CANARY="$SEL_CANARY,feature_flag_variant=\"on\""
M_COUNT=http_server_request_duration_seconds_count
M_BUCKET=http_server_request_duration_seconds_bucket
LE=$(calc "$LATENCY_THRESHOLD_S")                  # the bucket the latency SLI counts up to; R-05 has it on the ladder

# A step fails when the canary's bad share is above max_burn_rate x (1 - objective) ...
T_AV=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
T_LAT=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
T_AV_PCT=$(calc "100 * $T_AV")
T_LAT_PCT=$(calc "100 * $T_LAT")
# ... and only over enough bad searches to tell it from the honest floor (trap 5: the first 5xx is not a signal): at
# least as many as the threshold itself means at min_requests, 7.5 -> 8 for availability and 15 for latency here.
MIN_BAD_AV=$(ceil "$T_AV * $MIN_REQUESTS")
MIN_BAD_LAT=$(ceil "$T_LAT * $MIN_REQUESTS")

# The mechanics of looking, which are not part of the SLO:
LOOK_FROM_S=10        # no judgement before a step is this old: a range needs two scrapes to give a number
NO_DATA_S=20          # a canary with no series this far into a step is not a canary that works
RECENT_S=15           # the window of the stall test
STARVE_FRACTION=0.5   # a stall is a share below this fraction of the one the weight predicts
STARVE_PCT=$(calc "100 * $STARVE_FRACTION")
STALL_LOOKS=2         # a stall is judged at this many looks in a row; every look that suspects one logs its evidence
STALL_SEEN=20         # a hang answers at least this many searches before it stops (R-30: k in [20, 120]): fewer is no stall
PATIENCE_S=30         # a step that has not passed this long after its min_duration is not going to
RESERVE_S=20          # time_left_s below this: stop waiting while there is time to roll back and write the record
PROM_FAILS_MAX=3      # looks in a row that Prometheus did not answer: the gate is blind, so fail closed

N=0; B5=0; BS=0; SHARE=0
# read_canary <look_at> <window s> <recent window s>: the four numbers of one look, all evaluated at <look_at>:
#   N      canary searches counted over the window
#   B5     of them answered 5xx          ("or vector(0)": a sum over no 5xx series is empty, and it means 0, trap 2)
#   BS     of them slower than the SLO's threshold (count minus the bucket up to LE)
#   SHARE  the canary's share of ALL searches over the recent window, from one query (trap 4)
# Returns 0 with all four set, 1 when Prometheus failed (the log says how), 2 for NO DATA (the canary has no series yet).
read_canary() {
  local look_at=$1 w=$2 v=$3 rc q
  q="sum(increase(${M_COUNT}{${SEL_CANARY}}[${w}s]))"
  N=$(prom_query "$q" "$look_at") && rc=0 || rc=$?
  (( rc == 0 )) || return "$rc"
  q="sum(increase(${M_COUNT}{${SEL_CANARY},http_response_status_code=~\"5..\"}[${w}s])) or vector(0)"
  B5=$(prom_query "$q" "$look_at") && rc=0 || rc=$?
  (( rc == 0 )) || return "$rc"
  q="clamp_min(sum(increase(${M_COUNT}{${SEL_CANARY}}[${w}s])) - sum(increase(${M_BUCKET}{${SEL_CANARY},le=\"${LE}\"}[${w}s])), 0)"
  BS=$(prom_query "$q" "$look_at") && rc=0 || rc=$?
  (( rc == 0 )) || return "$rc"
  q="sum(increase(${M_COUNT}{${SEL_CANARY}}[${v}s])) / sum(increase(${M_COUNT}{${SEL_ALL}}[${v}s]))"
  SHARE=$(prom_query "$q" "$look_at") && rc=0 || rc=$?
  return "$rc"
}

# diag_stall <look_at> <window s> <recent window s> <what>: the evidence behind a look with a low canary share, as one line
# in the log, after <what> the look says it suspects - whether Prometheus scrapes the canary at all (now, and the worst scrape of the window), how many samples its
# busiest series has in the window, how old the newest one is, the canary's search counter and how many searches the stable
# build got over the same time. It only reads, every query may fail, and it never decides anything.
diag_stall() {
  local look_at=$1 w=$2 v=$3 what=$4 up up_min scrape samples age counter stable_inc series rc=0
  up=$(prom_query "min(up{job=\"svcdesk\",track=\"canary\"})" "$look_at" 2>/dev/null) || rc=$?
  if (( rc == 1 )); then      # Prometheus itself did not answer: the rest would only wait for the same timeouts
    log "$tag: $what; no evidence: Prometheus did not answer the diagnostic query"
    return 0
  fi
  (( rc == 0 )) || up=none
  up_min=$(prom_query "min(min_over_time(up{job=\"svcdesk\",track=\"canary\"}[${w}s]))" "$look_at" 2>/dev/null) || up_min=none
  scrape=$(prom_query "max(max_over_time(scrape_duration_seconds{job=\"svcdesk\",track=\"canary\"}[${w}s]))" "$look_at" 2>/dev/null) || scrape=none
  samples=$(prom_query "max(count_over_time(${M_COUNT}{${SEL_CANARY}}[${w}s]))" "$look_at" 2>/dev/null) || samples=none
  age=$(prom_query "time() - max(timestamp(${M_COUNT}{${SEL_CANARY}}))" "$look_at" 2>/dev/null) || age=none
  counter=$(prom_query "sum(${M_COUNT}{${SEL_CANARY}})" "$look_at" 2>/dev/null) || counter=none
  stable_inc=$(prom_query "sum(increase(${M_COUNT}{${SEL_ALL},track=\"stable\"}[${v}s]))" "$look_at" 2>/dev/null) || stable_inc=none
  series=$(curl -sS --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode \
    "query=count_over_time(${M_COUNT}{${SEL_CANARY}}[${w}s])" --data-urlencode "time=$look_at" 2>/dev/null \
    | jq -r '[.data.result[]? | "\(.metric.http_response_status_code // "?"):\(.value[1])"] | join(" ")' 2>/dev/null) || series=""
  [[ $up =~ ^[0-9.e+-]+$ ]] && up=$(fmt "$up" 0)
  [[ $up_min =~ ^[0-9.e+-]+$ ]] && up_min=$(fmt "$up_min" 0)
  [[ $scrape =~ ^[0-9.e+-]+$ ]] && scrape=$(fmt "$scrape" 2)
  [[ $samples =~ ^[0-9.e+-]+$ ]] && samples=$(fmt "$samples" 0)
  [[ $age =~ ^[0-9.e+-]+$ ]] && age=$(fmt "$age" 0)
  [[ $counter =~ ^[0-9.e+-]+$ ]] && counter=$(fmt "$counter" 0)
  [[ $stable_inc =~ ^[0-9.e+-]+$ ]] && stable_inc=$(fmt "$stable_inc" 0)
  log "$tag: $what; evidence: canary up=${up} (lowest in the window ${up_min}), slowest scrape ${scrape} s, samples per series in the window [${series:-none}] (busiest ${samples}), newest sample ${age} s old, search counter ${counter}, stable searches over the last ${v} s ${stable_inc}"
  return 0
}

# rollback <reason>: the stable build takes every request again, in ONE call (never through 0 0, trap 1), then the record.
rollback() {
  local reason=$1 i ok=0
  if [[ $RELEASE_STRATEGY == flag ]]; then
    # The flag first: it stops the candidate's path on the next search, wherever the weights are. Best effort - the
    # weights below are the routing that is read back.
    for i in 1 2 3; do
      if set_flag_percent 0; then
        record_action closed-loop "set flag $FLAG_NAME to 0 % (roll back: every search takes 2.0.0's path again)"
        break
      fi
      sleep 1
    done
  fi
  for i in 1 2 3; do
    if set_weights 100 0; then ok=1; break; fi
    sleep 1
  done
  (( ok == 1 )) || die "could not roll back: Caddy did not take 100/0 in three tries"
  record_action closed-loop "set weights 100/0 (roll back)"
  finish rolled-back "$reason"
}

# promote <reason>: the candidate takes every request, then the record.
promote() {
  local reason=$1 i ok=0
  if [[ $RELEASE_STRATEGY == flag ]]; then
    # The candidate already serves every request (dark); promoting is the flag at 100 %, seen to be taken. A try can
    # take 17 s, so one starts only while there is time left for it and for the rollback after it (lab6_deploy.timeout).
    local tried=0
    for i in 1 2 3; do
      check "$(time_left_s) > 25" || break
      tried=$(( tried + 1 ))
      if set_flag_percent 100 && flag_settled true 20; then ok=1; break; fi
      sleep 1
    done
    if (( ok != 1 )); then
      if (( tried == 0 )); then
        rollback "too little time left to put the flag at 100 % and see flagd take it: the candidate was not promoted"
      fi
      rollback "flagd did not take the flag to 100 %: the candidate was not promoted"
    fi
    record_action closed-loop "set flag $FLAG_NAME to 100 % (promote: every search takes the candidate's path, and the candidate serves every request)"
    finish promoted "$reason"
  fi
  for i in 1 2 3; do
    if set_weights 0 100; then ok=1; break; fi
    sleep 1
  done
  (( ok == 1 )) || rollback "Caddy did not take weights 0/100: the candidate was not promoted"
  record_action closed-loop "set weights 0/100 (promote: the candidate serves every request)"
  finish promoted "$reason"
}

log "gate: availability fails a step above ${T_AV_PCT} % (and at least ${MIN_BAD_AV} bad searches), latency above ${T_LAT_PCT} % slower than ${LE} s" \
    "(at least ${MIN_BAD_LAT}); a step passes after its min_duration with at least ${MIN_REQUESTS} canary searches; a stall is a canary share under" \
    "${STARVE_PCT} % of its weight's over ${RECENT_S} s at ${STALL_LOOKS} looks in a row, once ${STALL_SEEN} of its searches are counted; no data ${NO_DATA_S} s into a step, or a blind Prometheus, rolls back"

STATE=touched
n_steps=${#STEP_WEIGHTS[@]}

# The canary is replaced only while the stable build serves everything: a script run by hand after a promotion would
# otherwise start the candidate at the weight the last run left, in front of the users.
set_weights 100 0 || die "could not put the stable build at 100 %"
record_action closed-loop "set weights 100/0 (the stable build serves every request while the canary is replaced)"

if [[ $RELEASE_STRATEGY == flag ]]; then
  # Dark first. The stack's flag starts ON for everyone (the four canary runs need the candidate to behave as itself), so
  # nothing may reach the candidate before the flag is off and flagd has been seen to say so.
  set_flag_percent 0 || rollback "flagd did not take the flag off: the candidate was not put in place"
  flag_settled false || rollback "flagd still answers on after the flag was written off: the candidate was not put in place"
  record_action closed-loop "set flag $FLAG_NAME to 0 % (dark: with the flag off every search takes 2.0.0's path, whichever build serves it)"
fi

if start_canary "$CANDIDATE"; then
  record_action closed-loop "start svcdesk-canary with the candidate at weight 0"
else
  record_action closed-loop "start svcdesk-canary with the candidate at weight 0 (it did not answer /health)"
  record_action read-only "read svcdesk-canary's /health for 30 s: it never answered"
  rollback "the candidate did not start: svcdesk-canary never answered /health, so it never took a request"
fi
if [[ $RELEASE_STRATEGY == flag ]]; then
  set_weights 0 100 || rollback "Caddy did not take weights 0/100 for the dark start"
  record_action closed-loop "set weights 0/100 (dark: the candidate serves every request, and with the flag off every search takes 2.0.0's path)"
fi

summary=""
for (( i = 0; i < n_steps; i++ )); do
  w=${STEP_WEIGHTS[i]}
  min_s=${STEP_MIN_S[i]}
  step=$(( i + 1 ))
  if [[ $RELEASE_STRATEGY == flag ]]; then
    set_flag_percent "$w" || rollback "flagd did not take the flag to $w % for step $step"
    record_action closed-loop "set flag $FLAG_NAME to $w % of searches (step $step of $n_steps)"
  else
    set_weights $(( 100 - w )) "$w" || rollback "Caddy did not take weights $(( 100 - w ))/$w for step $step"
    record_action closed-loop "set weights $(( 100 - w ))/$w (step $step of $n_steps)"
  fi
  step_start=$(now_s)
  share_min=$(calc "$STARVE_FRACTION * $w / 100")
  looks=0
  prom_fails=0
  stalled=0
  passed=0
  while (( passed == 0 )); do
    sleep "$INTERVAL_S"
    elapsed=$(( $(now_s) - step_start ))
    tag="step $step/$n_steps ($w %) +${elapsed}s"
    if check "$(time_left_s) < $RESERVE_S"; then
      rollback "out of time: $(fmt "$(time_left_s)" 0) s left of the ${TIMEOUT_S} s timeout at +${elapsed} s of step $step ($w %)"
    fi
    (( elapsed >= LOOK_FROM_S )) || continue
    look_at=$(( $(now_s) - 1 ))
    win=$(( look_at - step_start ))                       # the step so far: never reaches back before it
    rec=$(( win < RECENT_S ? win : RECENT_S ))
    looks=$(( looks + 1 ))
    if (( looks == 1 )); then
      record_action read-only "read the canary's SLIs from Prometheus every ${INTERVAL_S} s in step $step: searches, 5xx and searches slower than ${LE} s since the step began, and its share of all searches over the last ${RECENT_S} s"
    fi
    rc=0
    read_canary "$look_at" "$win" "$rec" || rc=$?
    if (( rc == 1 )); then
      prom_fails=$(( prom_fails + 1 ))
      log "$tag: Prometheus gave no usable answer ($prom_fails of $PROM_FAILS_MAX)"
      (( prom_fails < PROM_FAILS_MAX )) \
        || rollback "the gate is blind: Prometheus gave no usable answer at $PROM_FAILS_MAX looks in a row (step $step, $KNOB $w %)"
      continue
    fi
    prom_fails=0
    if (( rc == 2 )); then
      if (( elapsed >= NO_DATA_S )); then
        rollback "no data: Prometheus has no canary searches $elapsed s into step $step ($KNOB $w %); a candidate that is not seen is not promoted"
      fi
      log "$tag: no data yet"
      continue
    fi
    summary="n=$(fmt "$N") 5xx=$(fmt "$B5") slow=$(fmt "$BS") canary share=$(fmt "$SHARE" 3) over ${rec} s ($KNOB predicts $(fmt "$w / 100" 2))"
    why=""
    if check "$B5 >= $MIN_BAD_AV && $N > 0 && $B5 / $N > $T_AV"; then
      why="availability: $(fmt "$B5" 0) of $(fmt "$N" 0) canary searches failed ($(fmt "100 * $B5 / $N") %) against a ${T_AV_PCT} % threshold at $KNOB $w"
    elif check "$BS >= $MIN_BAD_LAT && $N > 0 && $BS / $N > $T_LAT"; then
      why="latency: $(fmt "$BS" 0) of $(fmt "$N" 0) canary searches took longer than ${LE} s ($(fmt "100 * $BS / $N") %) against a ${T_LAT_PCT} % threshold at $KNOB $w"
    fi
    # A stall is judged apart. A hang answers at least STALL_SEEN searches before it stops (R-30), so a low share of a canary
    # that Prometheus has counted fewer searches of is a canary it has not seen yet: no data, which waits for NO_DATA_S like
    # an empty answer, and not a stall. A stall takes STALL_LOOKS looks in a row, and a step does not pass while one is open.
    stall_now=0
    if check "$SHARE < $share_min"; then
      rc=0
      seen=$(prom_query "sum(${M_COUNT}{${SEL_CANARY}})" "$look_at") || rc=$?
      (( rc == 0 )) || seen=$(( rc == 2 ? 0 : STALL_SEEN ))     # empty: none counted; an error: the stall rule keeps its say
      if check "$seen >= $STALL_SEEN"; then
        stall_now=1
      else
        diag_stall "$look_at" "$win" "$rec" "the canary share is low, but only $(fmt "$seen" 0) of its searches are counted: too few for a stall"
        if [[ -z $why ]] && (( elapsed >= NO_DATA_S )); then
          why="no data: Prometheus has counted only $(fmt "$seen" 0) canary searches $elapsed s into step $step ($KNOB $w %), too few to tell a hang from a canary it does not see; a candidate that is not seen is not promoted"
        fi
      fi
    fi
    if (( stall_now == 1 )); then
      stalled=$(( stalled + 1 ))
      diag_stall "$look_at" "$win" "$rec" "a stall is suspected (look $stalled of $STALL_LOOKS)"
      if [[ -z $why ]] && (( stalled >= STALL_LOOKS )); then
        why="stalled: the canary got $(fmt "100 * $SHARE" 1) % of the searches over the last ${rec} s where its $KNOB of $w % predicts that share, at $stalled looks in a row; under ${STARVE_PCT} % of it means its searches stopped arriving"
      fi
    else
      stalled=0
    fi
    if [[ -n $why ]]; then
      log "$tag: $summary -> FAIL"
      rollback "$why"
    elif (( stalled == 0 )) && check "$elapsed >= $min_s" && check "$N >= $MIN_REQUESTS"; then
      log "$tag: $summary -> step $step passed"
      passed=1
    elif check "$elapsed >= $min_s + $PATIENCE_S"; then
      log "$tag: $summary -> FAIL (patience)"
      rollback "step $step did not complete: $(fmt "$N" 0) of the ${MIN_REQUESTS} canary searches it needs after $elapsed s; the canary does not get its share of the traffic"
    elif (( stalled > 0 )); then
      log "$tag: $summary -> wait (a stall at $stalled of $STALL_LOOKS looks)"
    else
      log "$tag: $summary -> wait"
    fi
  done
done

promote "all $n_steps steps passed; the last look: $summary"
