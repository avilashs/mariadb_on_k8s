#!/usr/bin/env bash
# Checks ClickLens out at the commit pinned in versions.yaml (into .cache/clicklens/src) and builds its ops image
# (dbaas/clicklens-ops:dev). With --push <registry> also pushes it as <registry>/clicklens/ops:<tag>.
#
#   BASE_IMAGE=quay.io/fedora/python-312:latest hack/build-clicklens.sh --push $REGISTRY_SERVER
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="${ROOT}/.cache/clicklens"
pin() { awk -v key="$1" '/^clicklens:/{f=1; next} f && /^[^ #]/{f=0} f && $1==key":"{print $2; exit}' "${ROOT}/versions.yaml"; }
repo="$(pin repository)"; commit="$(pin commit)"
[[ -n "${repo}" && -n "${commit}" ]] || { echo "versions.yaml has no clicklens pin" >&2; exit 1; }
src="${CACHE}/src"
if [[ "$(git -C "${src}" rev-parse HEAD 2>/dev/null || true)" != "${commit}" ]]; then
  rm -rf "${src}" && mkdir -p "${src}"
  git -C "${src}" init -q
  git -C "${src}" fetch -q --depth 1 "${repo}" "${commit}"
  git -C "${src}" checkout -q FETCH_HEAD
fi
tag="$(grep -m1 'tag:' "${src}/charts/clicklens/values.yaml" | head -1 >/dev/null; awk '/ops: \{ repository/ {gsub(/[",}]/,"",$0); for(i=1;i<=NF;i++) if($i=="tag:") {print $(i+1); exit}}' "${src}/charts/clicklens/values.yaml")"
tag="${tag:-0.8.0}"
ctx="${CACHE}/ops-context"
rm -rf "${ctx}" && mkdir -p "${ctx}"
cp -r "${src}/ops/clicklens_ops" "${ctx}/"
cp "${ROOT}/tools/clicklens/Dockerfile.ops" "${ctx}/Dockerfile"
docker build --quiet --build-arg "BASE_IMAGE=${BASE_IMAGE:-python:3.13-slim}" -t "dbaas/clicklens-ops:dev" "${ctx}" >/dev/null
echo "built dbaas/clicklens-ops:dev from ${repo}@${commit:0:12} (tag ${tag} when pushed)"
if [[ "${1:-}" == "--push" ]]; then
  docker tag dbaas/clicklens-ops:dev "$2/clicklens/ops:${tag}" && docker push -q "$2/clicklens/ops:${tag}" | tail -1
fi
