#!/usr/bin/env bash
set -euo pipefail

# Installs cert-manager and the lab's local certificate authority.
# Run after setup-cluster.sh and before anything that creates an Ingress
# (setup-observability.sh, setup-argocd.sh, deploy-apps.sh, deploy-ai-agent.sh).
# Safe to re-run.

echo "=== AI SRE PoC — cert-manager + local CA ==="

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CERT_MANAGER_VERSION="v1.21.3"

helm repo add jetstack https://charts.jetstack.io 2>/dev/null || true
helm repo update jetstack

echo "Installing cert-manager ${CERT_MANAGER_VERSION}..."
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version "${CERT_MANAGER_VERSION}" \
  --values "${PROJECT_DIR}/helm-values/cert-manager-values.yaml" \
  --wait --timeout 300s

# The issuers are validated by cert-manager's webhook, which can take a few
# seconds to accept requests after its pod reports Ready.
echo "Creating the local CA and ClusterIssuers..."
for attempt in 1 2 3 4 5 6; do
  if kubectl apply -f "${PROJECT_DIR}/k8s/cert-manager/issuers.yaml"; then
    break
  fi
  [ "$attempt" = 6 ] && { echo "cert-manager webhook never became ready"; exit 1; }
  echo "  webhook not ready yet — retrying in 5s"
  sleep 5
done

kubectl -n cert-manager wait --for=condition=Ready certificate/local-ca --timeout=120s
kubectl wait --for=condition=Ready clusterissuer/local-ca --timeout=60s

echo ""
echo "=== cert-manager ready ==="
echo ""
echo "Ingresses annotated with cert-manager.io/cluster-issuer: local-ca now get"
echo "certificates automatically, served on https://<host>.localhost:18443."
echo ""
echo "Browsers will warn until you trust the root CA (optional, once per machine):"
echo "  kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\\.crt}' | base64 -d > ai-sre-local-ca.crt"
echo "  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ai-sre-local-ca.crt"
