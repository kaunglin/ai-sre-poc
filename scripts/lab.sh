#!/usr/bin/env bash
# =============================================================================
# lab.sh — one entry point for the AI SRE PoC lab.
#
#   ./scripts/lab.sh              interactive menu
#   ./scripts/lab.sh <command>    run one command (see ./scripts/lab.sh help)
#
# Wraps the individual setup/deploy/chaos scripts; they still work on their own.
# Written for macOS's bash 3.2 (no associative arrays, no mapfile).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CLUSTER="ai-sre-poc"
CONTEXT="k3d-${CLUSTER}"
REGISTRY="k3d-ai-sre-registry"
AGENT_URL="http://ai-sre.localhost:18080"   # scripts use HTTP: no CA needed
ORDERS_URL="http://orders.localhost:18080"

if [ -t 1 ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else
  B=""; DIM=""; G=""; Y=""; R=""; N=""
fi
say()  { printf '%s\n' "${B}==>${N} $*"; }
ok()   { printf '%s\n' "${G}✓${N} $*"; }
warn() { printf '%s\n' "${Y}!${N} $*"; }
die()  { printf '%s\n' "${R}✗${N} $*" >&2; exit 1; }

usage() {
  cat <<EOF
${B}AI SRE PoC lab${N} — ./scripts/lab.sh <command>   (no command: interactive menu)

${B}Cluster${N}
  setup              First-time install of everything (~15 min). Deletes an existing lab cluster.
  start              Start the stopped cluster and registry, wait until the lab is ready
  stop               Stop the cluster and registry. Keeps all data and incidents; frees CPU/RAM
  status             Nodes, pods per namespace, certificates, ArgoCD state
  urls               Every URL (HTTP and HTTPS) and how to get each password

${B}ArgoCD${N}
  argocd start       Scale ArgoCD back up
  argocd stop        Scale ArgoCD to zero (the cluster keeps running; argocd.localhost returns 503)
  argocd status      Show ArgoCD's workloads

${B}Testing${N}
  test alert         Send a synthetic alert through the agent — changes nothing in the cluster
  test crashloop     Scenario 1: bad image tag      → PodNotReady       → rollback_deployment
  test oom           Scenario 2: 32Mi memory limit  → PodCrashLoopBackOff / PodNotReady
  test latency       Scenario 3: +3s per request    → HighHTTPLatency (run 'test load' too)
  test db            Scenario 4: simulated DB outage → PodNotReady / HighHTTPErrorRate
  test load [N]      Send N requests to the order app (default 200) — latency/error alerts need traffic
  test reset         Undo every scenario
  incidents [HOURS]  List the agent's incidents from the last HOURS hours (default 24, max 168)

${B}Access${N}
  password           Print the AI SRE dashboard password
  trust-ca           Trust the lab's local CA on this Mac, so HTTPS has no browser warning (uses sudo)
  untrust-ca         Remove that trust again
EOF
}

need() { for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "$c is required but not installed"; done; }
docker_up() { docker info >/dev/null 2>&1 || die "Docker is not running — start OrbStack first"; }
cluster_exists() { k3d cluster list "$CLUSTER" >/dev/null 2>&1; }
cluster_running() {
  cluster_exists && kubectl --context "$CONTEXT" get nodes >/dev/null 2>&1
}
require_running() {
  cluster_running || die "The lab cluster is not running — run: ./scripts/lab.sh start"
  kubectl config use-context "$CONTEXT" >/dev/null
}
# Pods report Ready a few seconds before the Ingress routes to them, so wait for
# the URL itself. Any answer other than 502/503/504 (or no answer) counts as up.
wait_http() {  # wait_http URL [SECONDS]
  local url="$1" limit="${2:-90}" waited=0 code
  while [ "$waited" -lt "$limit" ]; do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$url" 2>/dev/null || echo 000)
    case "$code" in 000|502|503|504) ;; *) return 0 ;; esac
    sleep 2; waited=$((waited + 2))
  done
  return 1
}
confirm() {  # confirm "question" — returns 0 on y/yes
  local reply
  printf '%s [y/N] ' "$1"
  read -r reply || true
  case "$reply" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# ---- Cluster ----------------------------------------------------------------

cmd_setup() {
  need k3d kubectl helm docker openssl
  docker_up
  if cluster_exists; then
    warn "This DELETES the existing '$CLUSTER' cluster, its incidents and its registry, then rebuilds everything."
    confirm "Continue?" || { echo "Cancelled."; return 0; }
  fi
  if [ -z "${OPENAI_API_KEY:-}" ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then
    warn "Neither OPENAI_API_KEY nor ANTHROPIC_API_KEY is set — the agent will deploy but skip AI analysis."
    confirm "Continue without an API key?" || { echo "Cancelled. Export a key and re-run."; return 0; }
  fi
  local step
  for step in setup-cluster setup-cert-manager setup-observability setup-argocd deploy-apps deploy-ai-agent; do
    say "Running $step.sh"
    "$SCRIPT_DIR/$step.sh"
  done
  ok "Lab is ready"
  cmd_urls
}

cmd_start() {
  need k3d kubectl docker
  docker_up
  cluster_exists || die "No '$CLUSTER' cluster yet — run: ./scripts/lab.sh setup"
  if docker ps -a --format '{{.Names}}' | grep -qx "$REGISTRY"; then
    docker start "$REGISTRY" >/dev/null && ok "Registry running"
  fi
  say "Starting cluster '$CLUSTER'"
  # k3d's --wait can fail on restart with "serverlb failed to get ready": its
  # load balancer starts before the agents and crash-loops briefly on upstreams
  # it cannot resolve yet, then recovers. So a k3d error is not fatal here —
  # what counts is whether the API and the nodes come up.
  if ! k3d cluster start "$CLUSTER" --wait; then
    warn "k3d reported a startup error (usually its load balancer racing the nodes) — waiting for the cluster to settle"
  fi
  kubectl config use-context "$CONTEXT" >/dev/null
  local waited=0
  until kubectl get nodes >/dev/null 2>&1; do
    [ "$waited" -ge 180 ] && die "The Kubernetes API did not come up within 3 minutes — check: docker ps -a --filter name=k3d-${CLUSTER}"
    sleep 5; waited=$((waited + 5))
  done
  kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null || die "Nodes did not become Ready"
  ok "Nodes ready"
  say "Waiting for the lab's workloads (pods restart after a stop; this can take a few minutes)"
  local ns sts ready
  for ns in ingress-nginx cert-manager apps monitoring ai-sre-agent argocd; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    ready=true
    kubectl -n "$ns" wait --for=condition=Available deploy --all --timeout=300s >/dev/null 2>&1 || ready=false
    # StatefulSets (Loki, Prometheus, AlertManager, ArgoCD's controller) have no
    # Available condition; rollout status waits for their pods instead.
    for sts in $(kubectl -n "$ns" get statefulset -o name 2>/dev/null); do
      kubectl -n "$ns" rollout status "$sts" --timeout=300s >/dev/null 2>&1 || ready=false
    done
    if [ "$ready" = true ]; then ok "$ns"; else warn "$ns is not fully ready yet — check with: ./scripts/lab.sh status"; fi
  done
  wait_http "${AGENT_URL}/healthz" 120 || warn "The agent is not answering on ${AGENT_URL} yet"
  ok "Lab started"
  echo "  Dashboard: https://ai-sre.localhost:18443  (or ${AGENT_URL})"
}

cmd_stop() {
  need k3d docker
  cluster_exists || die "No '$CLUSTER' cluster to stop"
  say "Stopping cluster '$CLUSTER' (data and incidents are kept)"
  k3d cluster stop "$CLUSTER"
  if docker ps --format '{{.Names}}' | grep -qx "$REGISTRY"; then
    docker stop "$REGISTRY" >/dev/null && ok "Registry stopped"
  fi
  ok "Lab stopped. Start it again with: ./scripts/lab.sh start"
}

cmd_status() {
  need k3d kubectl
  if ! cluster_exists; then warn "No '$CLUSTER' cluster. Run: ./scripts/lab.sh setup"; return 0; fi
  if ! cluster_running; then warn "Cluster '$CLUSTER' exists but is stopped. Run: ./scripts/lab.sh start"; return 0; fi
  kubectl config use-context "$CONTEXT" >/dev/null
  say "Nodes"
  kubectl get nodes --no-headers | awk '{printf "  %-28s %s\n", $1, $2}'
  say "Pods ready, per namespace"
  local ns line
  for ns in ingress-nginx cert-manager apps monitoring ai-sre-agent argocd; do
    kubectl get ns "$ns" >/dev/null 2>&1 || { printf '  %-14s %s\n' "$ns" "${DIM}not installed${N}"; continue; }
    line=$(kubectl -n "$ns" get pods --no-headers 2>/dev/null | awk '
      { split($2,a,"/"); total++; if (a[1]==a[2] && $3=="Running") ready++; else bad=bad" "$1"("$3")" }
      END { printf "%d/%d%s", ready, total, (bad ? "  not ready:" bad : "") }')
    case "$line" in
      0/0*) printf '  %-14s %s\n' "$ns" "${DIM}scaled to zero${N}" ;;
      *"not ready"*) printf '  %-14s %s\n' "$ns" "${Y}${line}${N}" ;;
      *) printf '  %-14s %s\n' "$ns" "${G}${line}${N}" ;;
    esac
  done
  if kubectl get crd certificates.cert-manager.io >/dev/null 2>&1; then
    say "Certificates"
    kubectl get certificate -A --no-headers 2>/dev/null | awk '{printf "  %-14s %-16s ready=%s\n", $1, $2, $3}'
  fi
}

cmd_urls() {
  cat <<EOF
${B}Service URLs${N} — HTTPS on :18443 (browser warns until you run 'trust-ca'), HTTP on :18080

  AI SRE dashboard   https://ai-sre.localhost:18443        user admin, password: ./scripts/lab.sh password
  Order app          https://orders.localhost:18443
  Grafana            https://grafana.localhost:18443       admin / admin
  Prometheus         https://prometheus.localhost:18443
  AlertManager       https://alertmanager.localhost:18443
  ArgoCD             https://argocd.localhost:18443        admin / kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d

  Same hosts on http://<host>.localhost:18080 — always include the port.
EOF
}

# ---- ArgoCD -------------------------------------------------------------------

cmd_argocd() {
  require_running
  kubectl get ns argocd >/dev/null 2>&1 || die "ArgoCD is not installed — run scripts/setup-argocd.sh"
  case "${1:-status}" in
    start)
      say "Scaling ArgoCD up"
      kubectl -n argocd scale deploy --all --replicas=1 >/dev/null
      kubectl -n argocd scale statefulset --all --replicas=1 >/dev/null
      kubectl -n argocd rollout status deploy/argocd-server --timeout=180s >/dev/null
      kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=180s >/dev/null
      wait_http "http://argocd.localhost:18080/" 90 || warn "ArgoCD pods are up but the UI is not answering yet"
      ok "ArgoCD running — https://argocd.localhost:18443"
      ;;
    stop)
      say "Scaling ArgoCD to zero"
      kubectl -n argocd scale deploy --all --replicas=0 >/dev/null
      kubectl -n argocd scale statefulset --all --replicas=0 >/dev/null
      ok "ArgoCD stopped (its config is kept). Start again with: ./scripts/lab.sh argocd start"
      ;;
    status)
      kubectl -n argocd get deploy,statefulset
      ;;
    *) die "Usage: ./scripts/lab.sh argocd start|stop|status" ;;
  esac
}

# ---- Testing --------------------------------------------------------------------

dashboard_password() {
  kubectl -n ai-sre-agent get secret ai-sre-agent-secret \
    -o jsonpath='{.data.DASHBOARD_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null || true
}

# Signs in to the agent API; sets JAR to a cookie file removed on exit.
JAR=""
agent_login() {
  local pw code
  pw="$(dashboard_password)"
  [ -n "$pw" ] || die "No DASHBOARD_PASSWORD in ai-sre-agent-secret — re-run scripts/deploy-ai-agent.sh"
  JAR="$(mktemp)"
  trap 'rm -f "$JAR"' EXIT
  # The password goes in through a process-substituted file, never argv.
  code=$(curl -s -o /dev/null -w '%{http_code}' -c "$JAR" -H 'Content-Type: application/json' \
    --data-binary @<(printf '{"username":"admin","password":"%s"}' "$pw") "$AGENT_URL/login")
  [ "$code" = 200 ] || die "Dashboard sign-in failed (HTTP $code)"
}

cmd_incidents() {
  require_running
  local hours="${1:-24}"
  case "$hours" in ''|*[!0-9]*) die "HOURS must be a whole number" ;; esac
  [ "$hours" -ge 1 ] && [ "$hours" -le 168 ] || die "HOURS must be between 1 and 168 (7 days)"
  agent_login
  local since
  since=$(python3 -c "import datetime as d,sys; print((d.datetime.now(d.timezone.utc)-d.timedelta(hours=int(sys.argv[1]))).strftime('%Y-%m-%dT%H:%M:%SZ'))" "$hours")
  curl -s -b "$JAR" "$AGENT_URL/api/incidents?since=$since" | python3 -c '
import json, sys
from datetime import datetime
rows = json.load(sys.stdin)
if isinstance(rows, dict):
    sys.exit("Error: " + rows.get("error", str(rows)))
if not rows:
    print("No incidents in this window.")
for i in rows:
    t = datetime.fromisoformat(i["created_at"]).astimezone().strftime("%d %b %H:%M")
    action = i.get("recommended_action_type") or "-"
    print(f"{t}  {i['"'"'id'"'"']}  {i['"'"'status'"'"']:<17} {i['"'"'alert_name'"'"']:<24} {action:<20} {(i.get('"'"'pod'"'"') or '"'"''"'"')[:40]}")
'
  echo "${DIM}Approve or reject in the dashboard: ${AGENT_URL}${N}"
}

cmd_load() {
  require_running
  local n="${1:-200}" i code ok_count=0 err_count=0 start end
  case "$n" in ''|*[!0-9]*) die "N must be a whole number" ;; esac
  say "Sending $n requests to ${ORDERS_URL}/api/orders"
  start=$(date +%s)
  for ((i = 1; i <= n; i++)); do
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "${ORDERS_URL}/api/orders" || echo 000)
    case "$code" in 2*) ok_count=$((ok_count + 1)) ;; *) err_count=$((err_count + 1)) ;; esac
    if [ $((i % 25)) -eq 0 ]; then printf '  %d/%d sent (%d ok, %d errors)\n' "$i" "$n" "$ok_count" "$err_count"; fi
  done
  end=$(date +%s)
  ok "$n requests in $((end - start))s — $ok_count ok, $err_count errors"
}

cmd_test() {
  local what="${1:-}"
  case "$what" in
    alert)
      require_running
      agent_login
      curl -s -b "$JAR" -X POST "$AGENT_URL/api/test-alert" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("Test incident", d.get("incident_id"), "created")'
      ok "The analysis appears in the dashboard within ~15s: ${AGENT_URL}"
      ;;
    crashloop|oom|latency|db)
      require_running
      local script
      case "$what" in
        crashloop) script=inject-crashloop ;; oom) script=inject-oom ;;
        latency) script=inject-latency ;;     db) script=break-db ;;
      esac
      "$SCRIPT_DIR/chaos/$script.sh"
      echo ""
      ok "Fault injected. Alerts take 2–5 minutes. Watch with: ./scripts/lab.sh incidents 1"
      [ "$what" = latency ] && warn "Latency alerts need traffic — run: ./scripts/lab.sh test load 300"
      echo "  Undo with: ./scripts/lab.sh test reset"
      ;;
    load)  cmd_load "${2:-200}" ;;
    reset) require_running; "$SCRIPT_DIR/chaos/reset.sh" ;;
    *) die "Usage: ./scripts/lab.sh test alert|crashloop|oom|latency|db|load [N]|reset" ;;
  esac
}

# ---- Access ---------------------------------------------------------------------

cmd_password() {
  require_running
  local pw; pw="$(dashboard_password)"
  [ -n "$pw" ] || die "No dashboard password yet — run scripts/deploy-ai-agent.sh"
  echo "AI SRE dashboard — user: admin  password: $pw"
}

CA_FILE="${TMPDIR:-/tmp}/ai-sre-local-ca.crt"
export_ca() {
  require_running
  kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d > "$CA_FILE"
  [ -s "$CA_FILE" ] || die "No local CA found — run scripts/setup-cert-manager.sh"
}

cmd_trust_ca() {
  [ "$(uname)" = Darwin ] || die "trust-ca automates macOS only. Elsewhere, add the CA from: kubectl -n cert-manager get secret local-ca"
  export_ca
  echo "This adds the lab's root CA ('AI SRE PoC Local CA') to the macOS System keychain,"
  echo "so browsers trust https://*.localhost:18443 without a warning. Firefox keeps its own store."
  confirm "Trust it now? (asks for your Mac password)" || { echo "Cancelled. CA saved at $CA_FILE"; return 0; }
  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$CA_FILE"
  ok "Trusted. Restart the browser if it still warns."
}

cmd_untrust_ca() {
  [ "$(uname)" = Darwin ] || die "untrust-ca automates macOS only"
  export_ca
  sudo security remove-trusted-cert -d "$CA_FILE" && ok "Trust removed"
  sudo security delete-certificate -c "AI SRE PoC Local CA" /Library/Keychains/System.keychain >/dev/null 2>&1 || true
}

# ---- Interactive menu -----------------------------------------------------------

menu() {
  local options=(
    "Status" "Start cluster" "Stop cluster" "Show URLs" "Dashboard password"
    "ArgoCD: start" "ArgoCD: stop"
    "Test: synthetic alert" "Test: bad image (crashloop)" "Test: OOM" "Test: latency"
    "Test: DB outage" "Test: send traffic" "Test: reset everything" "List incidents (24h)"
    "Trust local CA" "First-time setup" "Help" "Quit"
  )
  echo "${B}AI SRE PoC lab${N}"
  PS3=$'\n'"Choose an option: "
  local choice
  select choice in "${options[@]}"; do
    case "$choice" in
      "Status") cmd_status ;;
      "Start cluster") cmd_start ;;
      "Stop cluster") cmd_stop ;;
      "Show URLs") cmd_urls ;;
      "Dashboard password") cmd_password ;;
      "ArgoCD: start") cmd_argocd start ;;
      "ArgoCD: stop") cmd_argocd stop ;;
      "Test: synthetic alert") cmd_test alert ;;
      "Test: bad image (crashloop)") cmd_test crashloop ;;
      "Test: OOM") cmd_test oom ;;
      "Test: latency") cmd_test latency ;;
      "Test: DB outage") cmd_test db ;;
      "Test: send traffic") cmd_test load 200 ;;
      "Test: reset everything") cmd_test reset ;;
      "List incidents (24h)") cmd_incidents 24 ;;
      "Trust local CA") cmd_trust_ca ;;
      "First-time setup") cmd_setup ;;
      "Help") usage ;;
      "Quit") return 0 ;;
      *) echo "Pick a number from the list." ;;
    esac
    echo ""
  done
}

# ---- Dispatch --------------------------------------------------------------------

main() {
  local cmd="${1:-}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    "")         if [ -t 0 ]; then menu; else usage; fi ;;
    setup)      cmd_setup ;;
    start)      cmd_start ;;
    stop)       cmd_stop ;;
    status)     cmd_status ;;
    urls)       cmd_urls ;;
    argocd)     cmd_argocd "$@" ;;
    test)       cmd_test "$@" ;;
    incidents)  cmd_incidents "$@" ;;
    password)   cmd_password ;;
    trust-ca)   cmd_trust_ca ;;
    untrust-ca) cmd_untrust_ca ;;
    help|-h|--help) usage ;;
    *) usage; echo ""; die "Unknown command: $cmd" ;;
  esac
}

main "$@"
