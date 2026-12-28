#!/usr/bin/env bash
# Validate manifests against the Kubernetes and CRD schemas.
#
#   KUBERNETES_SCHEMA_VERSION=… CRD_SCHEMAS=… scripts/ci/schemas.sh <cache dir> <file or directory>…
#
# kubeconform downloads the schemas from raw.githubusercontent.com, which now and then
# refuses a few of them (2026-12-28: four runs of this check across two repositories). A run
# whose only failures are downloads is tried again; what the earlier attempts fetched is in
# the cache. An invalid manifest, or a kind with no schema, fails at once.
set -euo pipefail

CACHE=$1
shift
mkdir -p "$CACHE"
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

for DELAY in 10 20 40 0; do
  RC=0
  kubeconform -strict -summary -output text -cache "$CACHE" \
    -kubernetes-version "$KUBERNETES_SCHEMA_VERSION" \
    -schema-location default -schema-location "$CRD_SCHEMAS" \
    "$@" >"$OUT" 2>&1 || RC=$?
  cat "$OUT"
  [ "$RC" -ne 0 ] || exit 0

  DOWNLOADS=$(grep -c 'failed validation: failed downloading schema' "$OUT" || true)
  if [ "$DOWNLOADS" -eq 0 ] || ! grep -q "Invalid: 0, Errors: $DOWNLOADS," "$OUT"; then
    exit "$RC"
  fi
  [ "$DELAY" -ne 0 ] || break
  echo "::warning::$DOWNLOADS schema downloads failed; trying again in ${DELAY}s"
  sleep "$DELAY"
done
echo "::error::the schemas could not be downloaded: run this job again"
exit 1
