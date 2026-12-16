#!/usr/bin/env bash
# Builds the on-call triage agent image (dbaas/db-triage-agent:dev) from the commit pinned in versions.yaml and,
# with --load, loads it into the kind cluster; with --push <registry> pushes it (a private registry).
#
#   hack/build-oncall-agent.sh [--load] [--push <registry>]
#
# The image is built offline: the agent's hash-locked requirements are downloaded on the host as wheels for the base
# image's Python (so the build container needs no network) and installed with --no-index --require-hashes.
# The repository is private: git needs credentials for it (in this sandbox the session's git proxy provides them).
# Behind a TLS-intercepting proxy set PIP_CERT to its CA bundle.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="${ROOT}/.cache/oncall-agent"
IMAGE="${ONCALL_AGENT_IMAGE:-dbaas/db-triage-agent:dev}"
KIND_CLUSTER="${KIND_CLUSTER:-dbaas}"

pin() { awk -v key="$1" '/^oncallAgent:/{f=1; next} f && /^[^ #]/{f=0} f && $1==key":"{gsub(/"/,"",$2); print $2; exit}' "${ROOT}/versions.yaml"; }
repo="$(pin repository)"
commit="$(pin commit)"
py="$(pin python)"
[[ -n "${repo}" && -n "${commit}" && -n "${py}" ]] || { echo "versions.yaml has no oncallAgent pin" >&2; exit 1; }

src="${CACHE}/src"
ctx="${CACHE}/context"
rm -rf "${ctx}"
mkdir -p "${src}" "${ctx}/wheels"

if [[ "$(git -C "${src}" rev-parse HEAD 2>/dev/null || true)" != "${commit}" ]]; then
  rm -rf "${src}" && mkdir -p "${src}"
  git -C "${src}" init -q
  git -C "${src}" fetch -q --depth 1 "${repo}" "${commit}"
  git -C "${src}" checkout -q FETCH_HEAD
fi
[[ "$(git -C "${src}" rev-parse HEAD)" == "${commit}" ]] || { echo "checked out the wrong commit" >&2; exit 1; }

# The lock file lists every dependency with hashes. Download exactly those files as binary wheels for the image.
python3 -m pip download --quiet --dest "${ctx}/wheels" --no-deps --require-hashes --only-binary=:all: \
  --python-version "${py}" --platform manylinux2014_x86_64 --platform manylinux_2_28_x86_64 --platform manylinux_2_17_x86_64 --platform any \
  -r "${src}/requirements.lock"
cp "${src}/requirements.lock" "${ctx}/"
cp -r "${src}/src" "${src}/runbooks" "${src}/postmortems" "${src}/eval_cases" "${ctx}/"
cp "${ROOT}/tools/db-oncall-agent/Dockerfile" "${ctx}/Dockerfile"

docker build --quiet --build-arg "BASE_IMAGE=${BASE_IMAGE:-python:3.12-slim}" -t "${IMAGE}" "${ctx}" >/dev/null
echo "built ${IMAGE} from ${repo}@${commit:0:12} ($(docker image inspect "${IMAGE}" --format '{{.Size}}' | awk '{printf "%.0f MB", $1/1048576}'))"

while (($#)); do
  case "$1" in
    --load) kind load docker-image "${IMAGE}" --name "${KIND_CLUSTER}" ;;
    --push) shift; docker tag "${IMAGE}" "$1/db-triage-agent:dev" && docker push "$1/db-triage-agent:dev" | tail -1 ;;
  esac
  shift
done
