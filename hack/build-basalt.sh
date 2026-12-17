#!/usr/bin/env bash
# Builds Basalt's two images from the commit pinned in versions.yaml: dbaas/basalt-control:dev (API, worker) and
# dbaas/basalt-cell:dev (cell agent, placement auditor). Both are scratch images around static Go binaries.
#
#   hack/build-basalt.sh [--push <registry>]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="${ROOT}/.cache/basalt"
pin() { awk -v key="$1" '/^basalt:/{f=1; next} f && /^[^ #]/{f=0} f && $1==key":"{print $2; exit}' "${ROOT}/versions.yaml"; }
repo="$(pin repository)"; commit="$(pin commit)"
[[ -n "${repo}" && -n "${commit}" ]] || { echo "versions.yaml has no basalt pin" >&2; exit 1; }
src="${CACHE}/src"
if [[ "$(git -C "${src}" rev-parse HEAD 2>/dev/null || true)" != "${commit}" ]]; then
  rm -rf "${src}" && mkdir -p "${src}"
  git -C "${src}" init -q
  git -C "${src}" fetch -q --depth 1 "${repo}" "${commit}"
  git -C "${src}" checkout -q FETCH_HEAD
fi
for img in control cell; do rm -rf "${CACHE}/${img}" && mkdir -p "${CACHE}/${img}"; done
(cd "${src}" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o "${CACHE}/control/" ./cmd/basalt-api ./cmd/basalt-worker \
  && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o "${CACHE}/cell/" ./cmd/basalt-agent ./cmd/basalt-audit)
cp "${ROOT}/tools/basalt/Dockerfile.control" "${CACHE}/control/Dockerfile"
cp "${ROOT}/tools/basalt/Dockerfile.cell" "${CACHE}/cell/Dockerfile"
docker build --quiet -t dbaas/basalt-control:dev "${CACHE}/control" >/dev/null
docker build --quiet -t dbaas/basalt-cell:dev "${CACHE}/cell" >/dev/null
echo "built dbaas/basalt-control:dev and dbaas/basalt-cell:dev from ${repo}@${commit:0:12}"
if [[ "${1:-}" == "--push" ]]; then
  for i in basalt-control basalt-cell; do docker tag "dbaas/${i}:dev" "$2/${i}:dev" && docker push -q "$2/${i}:dev" | tail -1; done
fi
