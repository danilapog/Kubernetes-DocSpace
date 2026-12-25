#!/usr/bin/env bash
# Installs the dependencies of ONLYOFFICE Apps the way docs/DEPENDENCIES.md describes: cert-manager,
# RabbitMQ Cluster Operator, Valkey operator, then MySQL, RabbitMQ and Valkey (tests/smoke/deps, scaled
# down for one node) in the namespace of the release.
# The versions are read from docs/DEPENDENCIES.md, so the documented ones are always tested.
#
# usage: install-deps.sh <kind|openshift>
# env:   NAMESPACE   namespace of the release (default docspace)
# On OpenShift nothing is granted to the dependencies: docs/OPENSHIFT.md says they need no custom SCC.
set -euo pipefail

PLATFORM="$1"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
CI_DIR="$ROOT/.github/ci"
DOC="$ROOT/docs/DEPENDENCIES.md"
NS="${NAMESPACE:-docspace}"
# shellcheck source=diagnose.sh
source "$CI_DIR/scripts/diagnose.sh"

documented() {  # documented <name> <sed expression printing the version>
  local version
  version=$(sed -n -E "$2" "$DOC" | head -n1)
  [[ -n "$version" ]] || { echo "::error::No version of $1 found in docs/DEPENDENCIES.md" >&2; return 1; }
  echo "$version"
}
CERT_MANAGER_VERSION=$(documented cert-manager 's/^helm install cert-manager --version ([^ ]+) .*/\1/p')
RABBITMQ_OPERATOR_URL=$(documented "RabbitMQ Cluster Operator" 's/^kubectl apply -f (https:.*cluster-operator\.yml)$/\1/p')
VALKEY_CHART_VERSION=$(documented "Valkey operator" 's/^helm install valkey --version ([^ ]+) .*/\1/p')

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -

echo "::group::Operators (cert-manager ${CERT_MANAGER_VERSION}, ${RABBITMQ_OPERATOR_URL}, Valkey operator ${VALKEY_CHART_VERSION})"
helm repo add jetstack https://charts.jetstack.io
helm repo add valkey https://valkey.io/valkey-helm/
helm repo update
helm install cert-manager --version "$CERT_MANAGER_VERSION" jetstack/cert-manager \
  --namespace cert-manager --create-namespace --set crds.enabled=true --wait --timeout 10m \
  || { diagnose cert-manager; exit 1; }
kubectl apply -f "$RABBITMQ_OPERATOR_URL"
helm install valkey --version "$VALKEY_CHART_VERSION" valkey/valkey-operator \
  --namespace valkey-operator-system --create-namespace --wait --timeout 10m \
  || { diagnose valkey-operator-system; exit 1; }
kubectl -n rabbitmq-system rollout status deploy/rabbitmq-cluster-operator --timeout=10m \
  || { diagnose rabbitmq-system; exit 1; }
echo "::endgroup::"

echo "::group::MySQL, RabbitMQ, Valkey in ${NS}"
rabbitmq="$ROOT/tests/smoke/deps/rabbitmq.yaml"
if [[ "$PLATFORM" == openshift ]]; then
  # The note about restricted-v2 in docs/DEPENDENCIES.md, "Deploy RabbitMQ"
  patch=$(mktemp)
  sed -n -E '/^> ```yaml/,/^> ```$/{/```/d;s/^> ?//p}' "$DOC" > "$patch"
  yq -e '.override.statefulSet' "$patch" > /dev/null || { echo "::error::No RabbitMQ override in docs/DEPENDENCIES.md"; exit 1; }
  PATCH="$patch" yq '.spec *= load(strenv(PATCH))' "$rabbitmq" > "${patch}.yaml"
  rabbitmq="${patch}.yaml"
  cat "$rabbitmq"
fi
kubectl apply -n "$NS" -f "$ROOT/tests/smoke/deps/mysql.yaml" -f "$ROOT/tests/smoke/deps/valkey.yaml"
# The webhook of the operator may be not ready yet right after its rollout
for attempt in $(seq 1 30); do
  kubectl apply -n "$NS" -f "$rabbitmq" && break
  (( attempt < 30 )) || exit 1
  sleep 5
done
echo "::endgroup::"

echo "::group::Wait for the dependencies"
{
  kubectl wait -n "$NS" --for=condition=complete job/mysql-db-provisioning --timeout=10m &&
  kubectl wait -n "$NS" --for=condition=AllReplicasReady rabbitmqcluster/rabbitmq --timeout=10m &&
  kubectl wait -n "$NS" --for=condition=Ready valkeycluster/valkey --timeout=10m
} || { diagnose "$NS"; exit 1; }
kubectl get pods,pvc -n "$NS" -o wide
echo "::endgroup::"
