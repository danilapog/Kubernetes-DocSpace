#!/usr/bin/env bash
# Resilience (chaos) scenarios against a release already deployed by deploy-test.sh (kind only).
#
# Every scenario: start an availability probe -> inject a fault -> remove it -> wait until the
# infrastructure (MySQL, RabbitMQ, Valkey, NFS server) is Ready, then until ONLYOFFICE Apps is Ready and
# the portal answers -> repeat a quick smoke subset (login, file round-trip, conversion, Socket.IO) until it
# passes. It is repeated because the portal answers before it works: after a crash of MySQL the services
# return errors for a while, until the dead connections leave their pools.
# A scenario fails if the portal does not recover ON ITS OWN within RECOVERY_TIMEOUT (no restarts by CI),
# the smoke subset does not pass within the same time after that (for "degraded but working" scenarios it
# also has to pass during the fault, at the first attempt),
# or a MAX_* threshold below is exceeded.
#
# Report columns:
#   outage      longest continuous period in which /api/2.0/settings did not answer 200
#   infra       seconds from fault removal until the dependencies and the NFS server are Ready again
#   Apps lag    seconds from that moment until ONLYOFFICE Apps is Ready and answers: its own recovery time
#   works       seconds from that moment until the smoke subset passed, its own duration included
#
# env: NAMESPACE           (default docspace)
#      CHAOS_ONLY          regex, run only scenarios whose name matches
#      CHAOS_SKIP          regex, skip scenarios whose name matches
#      CHAOS_MESH          1 = install Chaos Mesh and run the network scenarios
#      CHAOS_MESH_VERSION  Chaos Mesh chart version
#      FAULT_DURATION      seconds a network fault is held (default 60)
#      RECOVERY_TIMEOUT    seconds to recover after the fault is removed (default 600)
#      MAX_DOWNTIME, MAX_APPS_LAG, MAX_WORKS
#                          seconds; fail when the value is above the limit (default: report only)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
CI_DIR="$ROOT/.github/ci"
export NAMESPACE="${NAMESPACE:-docspace}"
NS="$NAMESPACE"
NFS_NS=nfs
DEPS_RE='^(mysql|rabbitmq-server|valkey)-'   # the dependencies share the namespace with the release
FAULT_DURATION="${FAULT_DURATION:-60}"
RECOVERY_TIMEOUT="${RECOVERY_TIMEOUT:-600}"
CHAOS_MESH_VERSION="${CHAOS_MESH_VERSION:-2.8.4}"
# shellcheck source=../scripts/diagnose.sh
source "$CI_DIR/scripts/diagnose.sh"
# shellcheck source=../scripts/portal-url.sh
source "$CI_DIR/scripts/portal-url.sh"

# Database and cache (login), storage (file round-trip), RabbitMQ and Docs (conversion), Studio (Socket.IO)
SMOKE_QUICK='test_owner_can_log_in or test_uploaded_file_downloads_back_unchanged or test_document_server_converts_files or test_socket_endpoint_opens_a_session'

# ---------------------------------------------------------------- probe

set_url() { BASE_URL="$(portal_url)"; export BASE_URL; }

# A hanging portal counts as down
healthy() { [[ "$(curl -s -m 3 -o /dev/null -w '%{http_code}' "$BASE_URL/api/2.0/settings" 2>/dev/null)" == 200 ]]; }

smoke() { (cd "$ROOT" && pytest tests/smoke/core tests/smoke/docs -k "$1"); }   # smoke <pytest -k expression>

# Background loop: one request per second, "<epoch> <1|0>" per line
probe_start() {
  PROBE_LOG=$(mktemp)
  ( while :; do
      if healthy; then echo "$(date +%s) 1"; else echo "$(date +%s) 0"; fi
      sleep 1
    done ) > "$PROBE_LOG" 2>/dev/null &
  PROBE_PID=$!
}

# Prints the longest continuous outage in seconds (by timestamps, not by sample count)
probe_stop() {
  kill "$PROBE_PID" 2>/dev/null || true
  wait "$PROBE_PID" 2>/dev/null || true
  awk '$2 == 0 { if (!start) start = $1; cur = $1 - start + 1; if (cur > max) max = cur }
       $2 == 1 { start = 0 }
       END { print max + 0 }' "$PROBE_LOG"
}

# ---------------------------------------------------------------- recovery

# "<ready> <total>" of non-completed, non-terminating pods whose name matches the regex
# (with "not": does not match it)
pod_counts() {  # pod_counts <namespace> <regex> [not]
  kubectl get pods -n "$1" -o json 2>/dev/null | jq -r --arg re "$2" --arg not "${3:-}" '
    [.items[] | select(.status.phase != "Succeeded" and .metadata.deletionTimestamp == null)
              | select((.metadata.name | test($re)) != ($not == "not"))]
    | "\([.[] | select(.status.conditions // [] | any(.type == "Ready" and .status == "True"))] | length) \(length)"'
}
pod_total() { local r t; read -r r t < <(pod_counts "$@") || true; echo "${t:-0}"; }

# All pods Ready and at least as many as before the scenario: a killed pod that has not been
# recreated yet must not look like "everything is Ready"
pods_ready() {  # pods_ready <minimum pod count> <pod_counts args...>
  local ready total min="$1"; shift
  read -r ready total < <(pod_counts "$@") || return 1
  [[ -n "${total:-}" ]] && (( ready == total && total >= min ))
}
infra_ready() { pods_ready "$BASE_DEPS" "$NS" "$DEPS_RE" && pods_ready "$BASE_NFS" "$NFS_NS" .; }
apps_ready()  { pods_ready "$BASE_APPS" "$NS" "$DEPS_RE" not && healthy; }

# Sets INFRA_TIME and APPS_LAG (seconds, "-" if not reached)
wait_recovered() {
  local start=$SECONDS deadline=$((SECONDS + RECOVERY_TIMEOUT)) t_infra=""
  while (( SECONDS < deadline )); do
    set_url
    if [[ -z "$t_infra" ]] && infra_ready; then
      t_infra=$SECONDS; INFRA_TIME=$((t_infra - start))
      echo "infrastructure Ready after ${INFRA_TIME}s"
    fi
    if [[ -n "$t_infra" ]] && apps_ready; then
      APPS_LAG=$((SECONDS - t_infra))
      echo "ONLYOFFICE Apps Ready ${APPS_LAG}s after the infrastructure"
      return 0
    fi
    sleep 1
  done
  return 1
}

# Container restarts of the release: a dependency failure should not need them
apps_restarts() {
  kubectl get pods -n "$NS" -o json | jq --arg re "$DEPS_RE" \
    '[.items[] | select(.metadata.name | test($re) | not) | .status.containerStatuses[]?.restartCount] | add // 0' || echo 0
}

# ---------------------------------------------------------------- scenario runner

results=()
failed=0

over() { [[ -n "$2" && "$1" =~ ^[0-9]+$ ]] && (( $1 > $2 )); }   # over <value> <limit, may be empty>

run() {  # run <name> <function> [args...]
  local name="$1"; shift
  [[ -n "${CHAOS_ONLY:-}" && ! "$name" =~ ${CHAOS_ONLY} ]] && return 0
  [[ -n "${CHAOS_SKIP:-}" && "$name" =~ ${CHAOS_SKIP} ]] && return 0

  echo "::group::chaos: ${name}"
  local status=PASS note="" t0=$SECONDS r0 outage works="-" ts restarts
  BASE_DEPS=$(pod_total "$NS" "$DEPS_RE"); BASE_NFS=$(pod_total "$NFS_NS" .); BASE_APPS=$(pod_total "$NS" "$DEPS_RE" not)
  INFRA_TIME="-"; APPS_LAG="-"
  r0=$(apps_restarts)
  set_url
  probe_start

  if ! "$@"; then
    status=FAIL; note="scenario step failed"
    wait_recovered || true   # do not start the next scenario on a broken portal
  elif ! wait_recovered; then
    status=FAIL; note="not recovered in ${RECOVERY_TIMEOUT}s"
    diagnose "$NS"
  fi
  outage=$(probe_stop)

  if [[ "$status" == PASS ]]; then
    ts=$SECONDS
    until smoke "$SMOKE_QUICK"; do
      if (( SECONDS - ts >= RECOVERY_TIMEOUT )); then
        status=FAIL; note="smoke does not pass ${RECOVERY_TIMEOUT}s after recovery"
        diagnose "$NS"
        break
      fi
      sleep 10
    done
    works=$((SECONDS - ts))
  fi
  if [[ "$status" == PASS ]]; then
    if over "$outage" "${MAX_DOWNTIME:-}"; then
      status=FAIL; note="outage ${outage}s > MAX_DOWNTIME ${MAX_DOWNTIME}s"
    elif over "$APPS_LAG" "${MAX_APPS_LAG:-}"; then
      status=FAIL; note="Apps lag ${APPS_LAG}s > MAX_APPS_LAG ${MAX_APPS_LAG}s"
    elif over "$works" "${MAX_WORKS:-}"; then
      status=FAIL; note="works after ${works}s > MAX_WORKS ${MAX_WORKS}s"
    fi
  fi

  restarts=$(( $(apps_restarts) - r0 )); (( restarts >= 0 )) || restarts=0   # the counters of killed pods are gone
  results+=("${name}|${status}|${outage}|${INFRA_TIME}|${APPS_LAG}|${works}|${restarts}|$((SECONDS - t0))|${note}")
  echo "::endgroup::"
  if [[ "$status" != PASS ]]; then
    echo "::error::chaos ${name}: ${note}"
    failed=$((failed + 1))
  fi
}

# ---------------------------------------------------------------- faults

# Hard kill (no graceful shutdown) of pods whose name matches a regex: simulates a crash
kill_pods() {  # kill_pods <namespace> <name regex>
  local ns="$1" re="$2" pods
  mapfile -t pods < <(kubectl get pods -n "$ns" -o name | grep -E "$re" || true)
  (( ${#pods[@]} )) || { echo "::error::no pods match ${re} in ${ns}"; return 1; }
  echo "killing: ${pods[*]}"
  kubectl delete -n "$ns" "${pods[@]}" --grace-period=0 --force --wait=false || return 1
  sleep 5   # let the probe see the outage before the recovery wait starts
}

# Applies a Chaos Mesh experiment, checks it really reached some containers, holds it, removes it.
# With a smoke expression, runs it while the fault is active ("degraded but working"),
# otherwise just waits FAULT_DURATION.
mesh() {  # mesh <manifest name> [pytest -k expression during the fault]
  local rendered records rc=0
  rendered=$(mktemp --suffix .yaml)
  sed "s/<NAMESPACE>/${NS}/g" "$CI_DIR/chaos/mesh/$1.yaml" > "$rendered"
  kubectl apply -f "$rendered" || return 1

  # Injection is asynchronous; without this the smoke may run before the fault exists
  if ! kubectl wait -f "$rendered" --for=condition=AllInjected --timeout=120s; then
    echo "::error::$1: fault was not injected"
    kubectl describe -f "$rendered" | tail -40 || true
    rc=1
  else
    # AllInjected is also true when the selector matched nothing
    records=$(kubectl get -f "$rendered" -o json | jq '.status.experiment.containerRecords // [] | length')
    echo "$1: injected into ${records} container(s)"
    if (( records == 0 )); then
      echo "::error::$1: selector matched no pods"; rc=1
    elif [[ -n "${2:-}" ]]; then
      smoke "$2" || rc=1
    else
      sleep "$FAULT_DURATION"
    fi
  fi

  # Deletion waits for Chaos Mesh's finalizer, i.e. until the fault is recovered in every pod
  kubectl delete -f "$rendered" --wait=true --timeout=120s || rc=1
  return "$rc"
}

install_chaos_mesh() {
  echo "::group::Chaos Mesh ${CHAOS_MESH_VERSION}"
  helm repo add chaos-mesh https://charts.chaos-mesh.org > /dev/null
  helm repo update chaos-mesh > /dev/null
  # kind nodes run containerd; no dashboard, no DNS server (DNSChaos is not used)
  helm upgrade --install chaos-mesh chaos-mesh/chaos-mesh --version "$CHAOS_MESH_VERSION" \
    -n chaos-mesh --create-namespace \
    --set chaosDaemon.runtime=containerd \
    --set chaosDaemon.socketPath=/run/containerd/containerd.sock \
    --set controllerManager.replicaCount=1 \
    --set dashboard.create=false \
    --set dnsServer.create=false \
    --wait --timeout 10m || { diagnose chaos-mesh; return 1; }
  echo "::endgroup::"
}

# ---------------------------------------------------------------- scenarios

set_url
for _ in $(seq 60); do healthy && break; sleep 2; done
healthy || { echo "::error::The portal does not answer at ${BASE_URL} before chaos"; exit 1; }

# Services of ONLYOFFICE Apps
run router-kill             kill_pods "$NS" '^pod/router-'
run files-kill              kill_pods "$NS" '^pod/files-[0-9a-f]+-'
run api-kill                kill_pods "$NS" '^pod/api-[0-9a-f]+-'
run studio-kill             kill_pods "$NS" '^pod/studio-[0-9a-f]+-'
run docservice-kill         kill_pods "$NS" '^pod/docservice-'
run converter-kill          kill_pods "$NS" '^pod/converter-'

# Dependencies: the services must reconnect by themselves
run mysql-kill              kill_pods "$NS" '^pod/mysql-0$'
run rabbitmq-kill           kill_pods "$NS" '^pod/rabbitmq-server-'
run valkey-kill             kill_pods "$NS" '^pod/valkey-'
run nfs-server-kill         kill_pods "$NFS_NS" '^pod/nfs-server-'

# Network faults
if [[ "${CHAOS_MESH:-0}" == 1 ]]; then
  install_chaos_mesh
  run net-partition-mysql     mesh partition-mysql
  run net-partition-rabbitmq  mesh partition-rabbitmq
  run net-delay-mysql         mesh delay-mysql "$SMOKE_QUICK"
fi

# Everything at once, dependencies included, as after a power loss: the services start before MySQL,
# RabbitMQ and Valkey are up. The kind node itself cannot be restarted: the NFS server runs in it, and
# docker is not able to stop the node while its NFS mounts hang.
run all-kill                kill_pods "$NS" '^pod/'

# ---------------------------------------------------------------- report

sec() { if [[ "$1" =~ ^[0-9]+$ ]]; then echo "${1}s"; else echo "$1"; fi; }
{
  echo "### Chaos"
  echo "| scenario | result | outage | infra | Apps lag | works | Apps restarts | took | note |"
  echo "|---|---|---|---|---|---|---|---|---|"
  for r in "${results[@]}"; do
    IFS='|' read -r n s o inf lag sm rs t note <<< "$r"
    icon=✅; [[ "$s" == PASS ]] || icon=❌
    echo "| \`${n}\` | ${icon} ${s} | $(sec "$o") | $(sec "$inf") | $(sec "$lag") | $(sec "$sm") | ${rs} | $(sec "$t") | ${note} |"
  done
  echo
  echo "outage: longest period without an answer of the portal · infra: fault removed → dependencies + NFS Ready ·"
  echo "Apps lag: infra Ready → ONLYOFFICE Apps Ready and answering · works: then → the quick smoke subset passes"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

(( failed == 0 ))
