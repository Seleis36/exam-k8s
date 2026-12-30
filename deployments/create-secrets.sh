#!/usr/bin/env bash
# Crée les Secrets Kubernetes à partir de .env (non versionné) : aucun secret en clair dans les YAML.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ./.env; set +a
k() { kubectl --context minikube "$@"; }

k create secret generic postgres-secret -n db \
  --from-env-file=<(printf 'POSTGRES_USER=%s\nPOSTGRES_PASSWORD=%s\nPOSTGRES_DB=%s\n' "$DB_USER" "$DB_PASSWORD" "$DB_NAME") \
  --dry-run=client -o yaml | k apply -f -
k create secret generic backend-secret -n todolist \
  --from-env-file=<(printf 'DB_USER=%s\nDB_PASSWORD=%s\n' "$DB_USER" "$DB_PASSWORD") \
  --dry-run=client -o yaml | k apply -f -
