#!/usr/bin/env bash
# Configure le Database Secrets Engine de Vault (mode dev, token "root"). Identifiants lus dans ../../.env.
set -euo pipefail
cd "$(dirname "$0")"
set -a; . ../../.env; set +a
v() { kubectl --context minikube exec -i -n vault vault-0 -- env VAULT_TOKEN=root vault "$@"; }

v secrets list | grep -q '^database/' || v secrets enable database

# Le mot de passe passe par stdin pour ne pas apparaître dans la ligne de commande.
# Aucune rotation du compte racine n'est demandée (pas de "rotate-root").
printf '%s' "$DB_PASSWORD" | v write database/config/postgres \
  plugin_name=postgresql-database-plugin \
  allowed_roles=ro \
  connection_url='postgresql://{{username}}:{{password}}@postgres.db.svc.cluster.local:5432/tpkubernetes?sslmode=disable' \
  username="$DB_USER" password=-

v write database/roles/ro \
  db_name=postgres default_ttl=1h max_ttl=24h \
  creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
    GRANT CONNECT ON DATABASE tpkubernetes TO \"{{name}}\";
    GRANT USAGE ON SCHEMA public TO \"{{name}}\";
    GRANT SELECT ON ALL TABLES IN SCHEMA public TO \"{{name}}\";
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO \"{{name}}\";" \
  revocation_statements="ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM \"{{name}}\";
    REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM \"{{name}}\";
    REVOKE USAGE ON SCHEMA public FROM \"{{name}}\";
    REVOKE CONNECT ON DATABASE tpkubernetes FROM \"{{name}}\";
    DROP ROLE IF EXISTS \"{{name}}\";" \
  rollback_statements="DROP ROLE IF EXISTS \"{{name}}\";"
