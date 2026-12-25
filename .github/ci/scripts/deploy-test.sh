#!/usr/bin/env bash
# Installs (or upgrades) the chart, runs `helm test` and the smoke tests of tests/smoke.
#
# env: PLATFORM      kind | openshift
#      ARGS_DIR      output of chart-values.sh
#      RELEASE       release name (default docspace)
#      NAMESPACE     (default docspace)
#      BASE_CHART    optional path: install this chart first with its own images, create a portal in it,
#                    then upgrade to the PR chart. The owner and a file created before the upgrade have to be
#                    there after it (upgrade_marker.py).
#      ROUTE_HOST    openshift: the tests go through the Route
#      IMAGES_TAG    images under test, the portal must report their version
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
CI_DIR="$ROOT/.github/ci"
RELEASE="${RELEASE:-docspace}"
export NAMESPACE="${NAMESPACE:-docspace}"
TIMEOUT="${HELM_TIMEOUT:-20m}"
mapfile -t common_args < "${ARGS_DIR:?}/common.args"
mapfile -t pr_args < "${ARGS_DIR}/pr.args"
# shellcheck source=diagnose.sh
source "$CI_DIR/scripts/diagnose.sh"
# shellcheck source=portal-url.sh
source "$CI_DIR/scripts/portal-url.sh"

cd "$ROOT"
helm repo add onlyoffice https://download.onlyoffice.com/charts/stable > /dev/null
[[ "$PLATFORM" == openshift ]] || kubectl apply -n "$NAMESPACE" -f "$CI_DIR/manifests/router-nodeport.yaml"
BASE_URL="$(portal_url)"
export BASE_URL

if [[ -n "${BASE_CHART:-}" ]]; then
  echo "::group::Install base chart $(yq '.version' "$BASE_CHART/Chart.yaml")"
  helm dependency update "$BASE_CHART"
  helm install "$RELEASE" "$BASE_CHART" -n "$NAMESPACE" "${common_args[@]}" --wait --timeout "$TIMEOUT" \
    || { diagnose "$NAMESPACE"; exit 1; }
  kubectl get pods -n "$NAMESPACE" -o wide
  echo "::endgroup::"
  echo "::group::Create a portal before the upgrade"
  pytest tests/smoke/core/test_authentication.py tests/smoke/core/test_rooms.py
  python3 "$CI_DIR/scripts/upgrade_marker.py" create /tmp/upgrade-marker.json
  echo "::endgroup::"
fi

echo "::group::Install / upgrade chart $(yq '.version' Chart.yaml)"
helm dependency update .
helm upgrade --install "$RELEASE" . -n "$NAMESPACE" "${common_args[@]}" "${pr_args[@]}" --wait --timeout "$TIMEOUT" \
  || { diagnose "$NAMESPACE"; exit 1; }
kubectl get pods,pvc -n "$NAMESPACE" -o wide
echo "::endgroup::"

echo "::group::helm test"
helm test "$RELEASE" -n "$NAMESPACE" --logs --timeout 10m | tee /tmp/helm-test.log || { diagnose "$NAMESPACE"; exit 1; }
echo "::endgroup::"
# test_docspace.py exits 0 when only MySQL, Redis or RabbitMQ has failed, so its report is checked as well
if grep -E 'Check[A-Za-z]+ = Failed' /tmp/helm-test.log; then
  echo "::error::helm test reports a failed dependency"; exit 1
fi

if [[ -n "${BASE_CHART:-}" ]]; then
  # Before the smoke tests: they would create a new portal if the upgrade has lost the old one
  python3 "$CI_DIR/scripts/upgrade_marker.py" check /tmp/upgrade-marker.json
fi

echo "::group::Smoke tests (${BASE_URL})"
[[ "$PLATFORM" != openshift ]] || kubectl get route -n "$NAMESPACE" -o wide
# The portal reports major.minor.patch of the image tag
EXPECTED_VERSION=$(grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' <<< "${IMAGES_TAG:-}" || yq '.appVersion' Chart.yaml)
export EXPECTED_VERSION
# The cluster folder goes last: its persistence test restarts services
rc=0
pytest tests/smoke/core tests/smoke/docs tests/smoke/cluster --junitxml=smoke-report.xml || rc=$?
echo "::endgroup::"
python3 .github/scripts/smoke_report.py summary || rc=1
exit "$rc"
