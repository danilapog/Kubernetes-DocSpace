#!/usr/bin/env bash
# Decides which ONLYOFFICE Apps images from Docker Hub the chart is tested with.
# CI does not build images, it only uses what is already on Docker Hub.
#
# The version under test is appVersion from Chart.yaml (e.g. 4.1.0). The images are tagged
# <version>.<N> (release images also <version>); the build with the highest <N> that exists for ALL
# onlyoffice/apps-* images of values.yaml is used, so a build that is still being pushed is skipped.
#
# Sources:
#   auto            - newest release build of appVersion, else newest 4testing build, else fail
#   release         - onlyoffice/apps-*:<tag>            (public)
#   4testing        - onlyoffice/4testing-apps-*:<tag>   (private: needs DOCKERHUB_USERNAME / DOCKERHUB_TOKEN)
#   4testing-latest - newest 4testing build of appVersion
#
# Defaults: base branch release/* or hotfix/* -> 4testing-latest (falls back to auto), everything else -> auto.
# The images of ONLYOFFICE Docs, OpenSearch and the MCP server are the ones pinned in the chart.
#
# Env in:  INPUT_SOURCE, INPUT_TAG, BASE_REF, DOCKERHUB_USERNAME, DOCKERHUB_TOKEN,
#          CHART_FILE (default Chart.yaml), VALUES_FILE (default values.yaml)
# Out:     source, tag, prefix  -> $GITHUB_OUTPUT

set -euo pipefail

CHART_FILE="${CHART_FILE:-Chart.yaml}"
VALUES_FILE="${VALUES_FILE:-values.yaml}"
OUT="${GITHUB_OUTPUT:-/dev/stdout}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
REGISTRY="https://registry-1.docker.io"

source="${INPUT_SOURCE:-}"
tag="${INPUT_TAG:-}"

fail() { echo "::error::$*"; exit 1; }

# Prints all tags of a Docker Hub repo. Anonymous unless the Docker Hub secrets are set.
repo_tags() {  # repo_tags <onlyoffice/name>
  local auth="" token url="/v2/$1/tags/list?n=1000" headers body
  # Credentials go through stdin, not the command line
  [[ -n "${DOCKERHUB_USERNAME:-}" && -n "${DOCKERHUB_TOKEN:-}" ]] && auth="user = \"${DOCKERHUB_USERNAME}:${DOCKERHUB_TOKEN}\""
  token=$(curl -fsS --retry 3 --max-time 30 -K - \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$1:pull" <<< "$auth" | jq -r .token) || return 1
  headers=$(mktemp)
  while [[ -n "$url" ]]; do
    body=$(curl -fsS --retry 3 --max-time 30 -D "$headers" -K - "${REGISTRY}${url}" \
      <<< "header = \"Authorization: Bearer ${token}\"") || { rm -f "$headers"; return 1; }
    jq -r '.tags[]?' <<< "$body"
    url=$(tr -d '\r' < "$headers" | sed -n -E 's/^link: *<([^>]+)>; *rel="next".*/\1/Ip')
  done
  rm -f "$headers"
}

# Tags present in every image of a source: common_tags <release|4testing>
common_tags() {
  local prefix="" repo dir name
  [[ "$1" == 4testing ]] && prefix="4testing-"
  dir=$(mktemp -d)
  for repo in "${repos[@]}"; do
    name="${prefix}${repo#onlyoffice/}"
    repo_tags "onlyoffice/${name}" > "${dir}/${name}" 2> "${dir}/${name}.err" &
  done
  wait
  for repo in "${repos[@]}"; do
    name="${prefix}${repo#onlyoffice/}"
    if [[ ! -s "${dir}/${name}" ]]; then
      echo "::warning::onlyoffice/${name}: no access or no tags ($(tail -n1 "${dir}/${name}.err"))" >&2
      return 1
    fi
    sort -u "${dir}/${name}"
  done | sort | uniq -c | awk -v n="${#repos[@]}" '$1 == n { print $2 }'
}

# Newest <appVersion>[.N] build present in every image: newest_build <release|4testing>
newest_build() {
  local tags
  echo "Looking for the newest ${app_version}.N build of ${#repos[@]} images in ${1}" >&2
  tags=$(common_tags "$1") || return 1
  grep -E "^${app_version//./\\.}(\.[0-9]+)?$" <<< "$tags" | sort -V | tail -n1 | grep .
}

has_tag() { common_tags "$1" | grep -Fx -- "$2" > /dev/null; }

case "$source" in
  ""|auto|release|4testing|4testing-latest) ;;
  *) fail "Unknown images source '${source}' (allowed: auto, release, 4testing, 4testing-latest)" ;;
esac
[[ -z "$tag" || "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || fail "Invalid image tag '${tag}'"

mapfile -t repos < <(yq -r '.. | select(tag == "!!map" and has("repository")) | .repository
  | select(test("^onlyoffice/apps-"))' "$VALUES_FILE" | sort -u)
(( ${#repos[@]} )) || fail "No onlyoffice/apps-* images in ${VALUES_FILE}"
app_version="$(yq -r '.appVersion' "$CHART_FILE" | sed -E 's/^v//')"
[[ "$app_version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Cannot use appVersion '${app_version}' of ${CHART_FILE} (expected like 4.1.0)"

latest_is_default=false
if [[ -z "$source" && -z "$tag" && ( "${BASE_REF:-}" == release/* || "${BASE_REF:-}" == hotfix/* ) ]]; then
  source=4testing-latest; latest_is_default=true
fi
[[ -n "$source" ]] || source=auto

if [[ "$source" == 4testing-latest ]]; then
  source=4testing
  if [[ -z "$tag" ]] && ! tag="$(newest_build 4testing)"; then
    [[ "$latest_is_default" == true ]] || fail "No 4testing build of ${app_version} found"
    echo "::warning::No 4testing build of ${app_version} found, falling back to auto"
    source=auto
  fi
fi

if [[ -n "$tag" ]]; then
  candidates=("$source"); [[ "$source" == auto ]] && candidates=(release 4testing)
  source=""
  for candidate in "${candidates[@]}"; do
    has_tag "$candidate" "$tag" && { source="$candidate"; break; }
  done
  [[ -n "$source" ]] || fail "Tag '${tag}' does not exist for every chart image (checked: ${candidates[*]})"
else
  candidates=("$source"); [[ "$source" == auto ]] && candidates=(release 4testing)
  source=""
  for candidate in "${candidates[@]}"; do
    tag="$(newest_build "$candidate")" && { source="$candidate"; break; }
  done
  [[ -n "$source" ]] || fail "No build of appVersion ${app_version} found for every chart image (checked: ${candidates[*]}).\
 The 4testing images are private: check the secrets DOCKERHUB_USERNAME and DOCKERHUB_TOKEN, or set 'ci-images-tag:' in the PR description."
fi

prefix=""
[[ "$source" == 4testing ]] && prefix=4testing

{
  echo "source=${source}"
  echo "tag=${tag}"
  echo "prefix=${prefix}"
} >> "$OUT"

{
  echo "### Images under test"
  echo "| source | tag | images |"
  echo "|---|---|---|"
  echo "| \`${source}\` | \`${tag}\` | \`onlyoffice/${prefix:+${prefix}-}apps-*:${tag}\` (${#repos[@]}) |"
} >> "$SUMMARY"
echo "Resolved: source=${source} tag=${tag} prefix='${prefix}'"
