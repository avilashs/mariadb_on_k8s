#!/usr/bin/env bash
# Builds the installer image the catalog runs in Jobs (dbaas/installer:dev) and the catalog image (dbaas/dbaas-catalog:dev).
#
#   hack/build-installer.sh [--push <registry>]
#
# The installer holds the platform's charts, helmfile.d, hack/, scripts/, environments/ and versions.yaml, and the pinned
# helm, helmfile, kubectl and yq of .bin/ (make tools). Needs docker, go, and `make tools` done.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CTX="${ROOT}/.cache/installer"
rm -rf "${CTX}" && mkdir -p "${CTX}/opt/dbaas/.bin"
for t in helm helmfile kubectl yq; do cp "${ROOT}/.bin/${t}" "${CTX}/opt/dbaas/.bin/"; done
(cd "${ROOT}" && cp -r charts helmfile.d hack scripts environments versions.yaml "${CTX}/opt/dbaas/")
rm -rf "${CTX}/opt/dbaas/hack/testdata"
cp "${ROOT}/tools/dbaas-installer/Dockerfile" "${CTX}/Dockerfile"
docker build --quiet --build-arg "BASE_IMAGE=${BASE_IMAGE:-quay.io/fedora/fedora-minimal:41}" -t dbaas/installer:dev "${CTX}" >/dev/null
echo "built dbaas/installer:dev ($(docker image inspect dbaas/installer:dev --format '{{.Size}}' | awk '{printf "%.0f MB", $1/1048576}'))"

CAT="${ROOT}/.cache/dbaas-catalog"
rm -rf "${CAT}" && mkdir -p "${CAT}"
(cd "${ROOT}/tools" && CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags "-s -w" -o "${CAT}/dbaas-catalog" ./dbaas-catalog)
cp "${ROOT}/tools/dbaas-catalog/Dockerfile" "${CAT}/Dockerfile"
docker build --quiet -t dbaas/dbaas-catalog:dev "${CAT}" >/dev/null
echo "built dbaas/dbaas-catalog:dev"

if [[ "${1:-}" == "--push" ]]; then
  for i in installer dbaas-catalog; do docker tag "dbaas/${i}:dev" "$2/${i}:dev" && docker push -q "$2/${i}:dev" | tail -1; done
fi
