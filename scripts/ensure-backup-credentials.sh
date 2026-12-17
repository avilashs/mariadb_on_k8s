#!/usr/bin/env bash
# Copies the object store credentials of the platform into one instance namespace, as
# the Secret the backup objects reference (dbaas-backup-store). Idempotent: an existing
# Secret is left alone, so rotating the source does not silently change a running
# instance. Rotation: delete the copy, then run this script again (docs/operations.md).
#
#   scripts/ensure-backup-credentials.sh <context> <namespace> <platform-values-file>
set -euo pipefail
# shellcheck source=hack/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../hack/lib.sh"

context="$1"
namespace="$2"
platform="$3"
target="dbaas-backup-store"

if kubectl --context "${context}" -n "${namespace}" get secret "${target}" >/dev/null 2>&1; then
  exit 0
fi

source_ns="$(yq -r '.backupStore.credentialsNamespace' "${platform}")"
source_name="$(yq -r '.backupStore.credentialsSecret' "${platform}")"
[[ -n "${source_ns}" && "${source_ns}" != "null" ]] || die "backupStore.credentialsNamespace is not set in ${platform}"

# The two keys are copied as they are (base64), so no tool beyond kubectl is needed to rebuild the Secret.
akey="$(kubectl --context "${context}" -n "${source_ns}" get secret "${source_name}" -o jsonpath='{.data.access-key-id}')"
skey="$(kubectl --context "${context}" -n "${source_ns}" get secret "${source_name}" -o jsonpath='{.data.secret-access-key}')"
kubectl --context "${context}" apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
type: Opaque
metadata:
  name: ${target}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/part-of: dbaas
data:
  access-key-id: ${akey}
  secret-access-key: ${skey}
EOT
log "backup credentials copied into ${namespace}"
