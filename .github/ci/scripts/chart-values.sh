#!/usr/bin/env bash
# Prepares the Helm arguments of a run in <out-dir>:
#   common.args   dependencies, sizes, pull secret: valid for the base chart as well
#   pr.args       images under test and, on OpenShift, the parameters of docs/OPENSHIFT.md
# One argument per line. The connection and OpenShift parameters are taken from the documentation,
# so the install checks them too.
#
# usage: chart-values.sh <kind|openshift> <out-dir>
# env:   NAMESPACE, IMAGES_TAG, IMAGES_PREFIX, PULL_SECRET (optional), LICENSE_FILE (optional),
#        ROUTE_HOST (openshift)
set -euo pipefail

PLATFORM="$1" OUT="$2"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
NS="${NAMESPACE:-docspace}"
mkdir -p "$OUT"

# docs/DEPENDENCIES.md "Parameters for ONLYOFFICE Apps"
awk '/^## Parameters for ONLYOFFICE Apps/{f=1} f&&/^```yaml/{p=1;next} p&&/^```/{exit} p' \
  "$ROOT/docs/DEPENDENCIES.md" > "$OUT/dependencies.yaml"
yq -e '.connections.mysqlHost' "$OUT/dependencies.yaml" > /dev/null \
  || { echo "::error::No parameters found in docs/DEPENDENCIES.md"; exit 1; }

# One node cannot satisfy the default CPU requests
python3 "$ROOT/.github/scripts/ci_values.py" "$ROOT/values.yaml" > "$OUT/requests.yaml"

common=(
  -f "$OUT/requests.yaml"
  -f "$OUT/dependencies.yaml"
  -f "$ROOT/tests/smoke/values/minimal.yaml"
  # DEPENDENCIES.md: the Valkey host has to name the namespace of the release
  --set "connections.redisHost=valkey-valkey.${NS}.svc.cluster.local"
)
# The wizard of the ENTERPRISE edition (chart default) can ask for a license file. Without one the
# COMMUNITY edition is installed: the chart takes it from connections.installationType.
if [[ -z "${LICENSE_FILE:-}" ]]; then
  echo "::warning::Secret DOCSPACE_LICENSE_B64 is not set, testing the COMMUNITY edition instead of ENTERPRISE"
  common+=(--set "global.installationType=" --set "connections.installationType=COMMUNITY")
fi
[[ -n "${PULL_SECRET:-}" ]] && common+=(--set "imagePullSecrets=${PULL_SECRET}")

pr=(--set "images.tag=${IMAGES_TAG:?}")
[[ -n "${IMAGES_PREFIX:-}" ]] && pr+=(--set "images.repoPrefix=${IMAGES_PREFIX}")

if [[ "$PLATFORM" == openshift ]]; then
  common+=(--set persistence.storageClass=ci-local --set docs.persistence.storageClass=ci-local)
  # docs/OPENSHIFT.md "Example install command": all its --set parameters as they are
  mapfile -t documented < <(
    awk '/^## Example install command/{f=1} f && /^ *--set /' "$ROOT/docs/OPENSHIFT.md" \
      | sed -e "s/<NAMESPACE>/${NS}/g; s/<HOSTNAME>/${ROUTE_HOST:?}/g" -e 's/\\$//' \
      | python3 -c 'import shlex, sys; print("\n".join(shlex.split(sys.stdin.read())))'
  )
  (( ${#documented[@]} > 2 )) || { echo "::error::No --set parameters found in docs/OPENSHIFT.md"; exit 1; }
  pr+=("${documented[@]}")
fi

printf '%s\n' "${common[@]}" > "$OUT/common.args"
printf '%s\n' "${pr[@]}" > "$OUT/pr.args"
echo "--- dependencies.yaml"; cat "$OUT/dependencies.yaml"
echo "--- common.args"; cat "$OUT/common.args"
echo "--- pr.args"; cat "$OUT/pr.args"
