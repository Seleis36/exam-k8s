#!/usr/bin/env bash
# Déploiement complet (phases 1 à 5) sur le profil Minikube "minikube". Rejouable.
# Prérequis : ../.env rempli (modèle : ../.env.example) et au moins ~8 Go de RAM pour Minikube.
set -euo pipefail
cd "$(dirname "$0")"
k() { kubectl --context minikube "$@"; }
h() { helm --kube-context minikube "$@"; }

# --- Images
docker build -t exam-kubernetes-backend:latest ../backend
docker build -t exam-kubernetes-frontend:latest --build-arg VITE_API_BASE_URL="" ../frontend
minikube image load exam-kubernetes-backend:latest
minikube image load exam-kubernetes-frontend:latest

# --- Dépôts Helm
h repo add prometheus-community https://prometheus-community.github.io/helm-charts
h repo add hashicorp https://helm.releases.hashicorp.com
h repo add jetstack https://charts.jetstack.io
h repo add opensearch https://opensearch-project.github.io/helm-charts
h repo add fluent https://fluent.github.io/helm-charts
h repo update

# --- Phase 1 : application et base de données
k apply -f namespaces.yaml
./create-secrets.sh
k apply -f configmaps.yaml -f rbac.yaml -f database/postgres.yaml
k apply -f backend-deployment.yaml -f backend-service.yaml -f frontend-deployment.yaml -f frontend-service.yaml
k rollout status -n db deploy/postgres --timeout=300s
k rollout status -n todolist deploy/exam-kubernetes-backend-deployment --timeout=300s
POD=$(k get pod -n todolist -l app=backend -o jsonpath='{.items[0].metadata.name}')
k cp ../resources/init_db.py "todolist/$POD:/tmp/init_db.py"
k exec -n todolist "$POD" -- python3 /tmp/init_db.py

# --- Phase 2 : Prometheus et Grafana
h upgrade --install prometheus prometheus-community/kube-prometheus-stack --version 96.13.1 \
  -n monitoring --create-namespace -f monitoring/values-kube-prometheus-stack.yaml --wait --timeout 10m
k apply -f monitoring/servicemonitor.yaml -f monitoring/prometheusrule.yaml

# --- Phase 3 : Vault (mode dev : la configuration est perdue si le pod redémarre)
h upgrade --install vault hashicorp/vault --version 0.35.0 -n vault --create-namespace \
  --set server.dev.enabled=true --set injector.enabled=false
k wait -n vault --for=condition=Ready pod/vault-0 --timeout=300s
./vault/configure.sh

# --- Phase 4 : cert-manager, Ingress, HTTPS
h upgrade --install cert-manager jetstack/cert-manager --version v1.22.0 \
  -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 5m
minikube addons enable ingress
k rollout status -n ingress-nginx deploy/ingress-nginx-controller --timeout=300s
k apply -f cert-manager/
k wait -n todolist --for=condition=Ready certificate/app-localhost-tls --timeout=120s
k apply -f ingress/ingress.yaml

# --- Phase 5 : OpenSearch, Dashboards, Fluent Bit
h upgrade --install opensearch opensearch/opensearch --version 3.11.0 -n logging --create-namespace \
  -f ../resources/values-opensearch.yaml -f logging/values-opensearch-override.yaml
h upgrade --install opensearch-dashboards opensearch/opensearch-dashboards --version 3.10.0 \
  -n logging -f ../resources/values-opensearch-dashboards.yaml
k apply -f logging/fluent-bit-custom-parsers.yaml
h upgrade --install fluent-bit fluent/fluent-bit --version 0.59.1 -n logging -f ../resources/values-fluentbit.yaml
k rollout status -n logging statefulset/opensearch-cluster-master --timeout=600s

cat <<'MSG'

Terminé. Étapes manuelles :
  - HTTPS (autre terminal) : sudo -E kubectl --context minikube port-forward -n ingress-nginx svc/ingress-nginx-controller 443:443
  - Grafana : importer ../resources/dashboard.json
  - OpenSearch Dashboards : créer l'index pattern todolist* (champ @timestamp)
MSG
