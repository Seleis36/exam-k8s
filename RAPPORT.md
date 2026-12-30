# Rapport — Examen Kubernetes (application TodoList)

## 1. Déploiement

```bash
cp .env.example .env        # renseigner DB_USER, DB_PASSWORD
./deployments/deploy.sh
```

Arborescence :

| Emplacement | Contenu |
|---|---|
| `deployments/*.yaml` | Namespaces, ConfigMaps, RBAC, Deployments et Services backend/frontend |
| `deployments/create-secrets.sh` | Création des Secrets depuis `.env` |
| `deployments/database/` | PVC, Deployment et Service PostgreSQL |
| `deployments/monitoring/` | Values Prometheus, ServiceMonitor, PrometheusRule, export du dashboard |
| `deployments/vault/` | Configuration du Database Secrets Engine |
| `deployments/cert-manager/`, `deployments/ingress/` | Issuer, Certificate, Ingress TLS |
| `deployments/logging/` | Parsers Fluent Bit, complément de values OpenSearch |
| `resources/values-*.yaml` | Values fournis, utilisés sans modification |
| `captures/` | Captures d'écran |

Versions des charts : kube-prometheus-stack 96.13.1, vault 0.35.0, cert-manager v1.22.0, opensearch 3.11.0, opensearch-dashboards 3.10.0, fluent-bit 0.59.1.

## 2. Architecture finale

```mermaid
flowchart LR
  U[Navigateur] -- "HTTPS app.localhost" --> I[Ingress nginx]
  I -- "/api" --> B[backend x3]
  I -- "/" --> F[frontend x3]
  F -- "/health /ready /version" --> B
  B --> P[(PostgreSQL - ns db - PVC)]
  B -- "create pods (RBAC)" --> K[API Kubernetes]
  CM[cert-manager] -- "Secret app-localhost-tls" --> I
  PR[Prometheus] -- "ServiceMonitor /metrics" --> B
  G[Grafana] --> PR
  FB[Fluent Bit] -- "logs backend + frontend" --> OS[(OpenSearch)]
  D[OpenSearch Dashboards] --> OS
  V[Vault] -- "rôles temporaires en lecture seule" --> P
```

Namespaces : `todolist`, `db`, `monitoring`, `vault`, `cert-manager`, `ingress-nginx`, `logging`.

## 3. Choix de la base de données

**PostgreSQL 18** (`postgres:18-alpine`).

- Le backend utilise `psycopg2` et le script d'initialisation du PostgreSQL standard (`SERIAL`).
- Une seule instance suffit ici. CockroachDB apporte la distribution, peu utile sur un cluster à un nœud, pour une mise en œuvre plus lourde.
- Depuis la version 18, l'image attend le volume sur `/var/lib/postgresql` (et non `/var/lib/postgresql/data`).
- Deployment à un réplica avec la stratégie `Recreate`, pour ne jamais avoir deux pods sur le même volume. En production, un StatefulSet ou un opérateur serait préférable.

## 4. Décisions techniques

### Application
- **Probes** : liveness sur `/health` (le processus répond), readiness sur `/ready` (la base répond). Une panne de base retire le pod du Service sans le redémarrer.
- **`PGCONNECT_TIMEOUT=2`** : sans lui, la connexion à une base arrêtée restait bloquée. Les routes `async` appelant `psycopg2` de façon synchrone, `/health` ne répondait plus et les pods redémarraient en boucle. Avec ce délai : `/health` 200, `/ready` 503, aucun redémarrage (capture 29).
- **Ressources** : valeurs du sujet pour backend et frontend ; PostgreSQL a aussi des requests et limits.
- **Configuration** : ConfigMaps pour le non sensible, Secrets pour les identifiants. Les Secrets sont créés depuis `.env` (ignoré par git) : aucun mot de passe dans les YAML. Un Secret Kubernetes reste encodé en base64, pas chiffré.
- **RBAC** : ServiceAccount `todolist-app`, Role limité à `create` sur `pods` dans `todolist`. Le frontend n'appelle pas l'API, son token n'est donc pas monté.
- **Logs uvicorn** : le parser fourni attend un horodatage que uvicorn n'écrit pas par défaut. Une configuration de log (ConfigMap `backend-log-config`) l'ajoute, sans modifier le code.
- **Conteneur frontend** nommé `frontend` : la règle `rewrite_tag` de Fluent Bit filtre sur ce nom.

### Monitoring
- Le label `release: prometheus` sur le ServiceMonitor et la PrometheusRule permet au Prometheus du chart de les sélectionner.
- Relabeling : `pod_name` et `namespace`.
- Alertmanager désactivé (non demandé, économie de mémoire).
- Accès Grafana : `kubectl port-forward svc/prometheus-grafana 3000:80 -n monitoring` (le service écoute sur le port 80, la commande du sujet avec `3000` seul ne fonctionne pas).

### Vault
- Mode dev, comme demandé. **Stockage en mémoire** : après un redémarrage du pod, relancer `deployments/vault/configure.sh`.
- Pas de rotation du compte racine PostgreSQL.
- Rôle `ro`, TTL 1 h, maximum 24 h.
- **Écart avec le sujet** : ajout de `ALTER DEFAULT PRIVILEGES ... REVOKE` aux *revocation statements*. Les instructions de création accordent des privilèges par défaut ; sans les retirer, PostgreSQL refuse le `DROP ROLE`. La révocation a été testée.
- L'application garde ses identifiants statiques : Vault sert ici à générer et tester des accès temporaires. L'authentification Kubernetes (bonus) n'est pas configurée.

### HTTPS
- Issuer `selfSigned` et certificat `app.localhost` (90 jours, renouvelé 15 jours avant). Le navigateur affiche un avertissement, ce qui est attendu.
- Contrôleur : addon `ingress` de Minikube.

### Logs
- `values-opensearch.yaml` est complété par `DISABLE_INSTALL_DEMO_CONFIG=true` : les versions récentes exigent sinon un mot de passe administrateur, même plugin de sécurité désactivé.
- Le sujet cite `kubernetes/logging/values-fluentbit.yaml` ; le fichier fourni est `resources/values-fluentbit.yaml`.
- La sécurité d'OpenSearch est désactivée : acceptable en local uniquement.

## 5. CRD utilisées

| CRD | Fournie par | Rôle ici |
|---|---|---|
| `Issuer` | cert-manager | Autorité auto-signée dans `todolist` |
| `Certificate` | cert-manager | Déclare le certificat `app.localhost` et son Secret TLS |
| `CertificateRequest` | cert-manager | Demande intermédiaire, créée automatiquement |
| `ClusterIssuer`, `Order`, `Challenge` | cert-manager | Installées, non utilisées (portée cluster et ACME) |
| `ServiceMonitor` | Prometheus Operator | Cible de scraping du backend |
| `PrometheusRule` | Prometheus Operator | Les 5 alertes du groupe `backend.rules` |
| `Prometheus` | Prometheus Operator | Instance créée par le chart |

## 6. Alertes : résultats et limites

La PrometheusRule est celle du sujet (seul le label `release` est ajouté).

- **BackendDown** : déclenchée en supprimant le Deployment backend (capture 20).
- **HighErrorRate** : déclenchée avec des appels à `/api/error` (capture 19).
- **HighLatency**, **HighInflightRequests** : non déclenchées (charge trop faible, non testées).
- **BackendNotReady** : **ne peut pas se déclencher telle qu'écrite**. Le `and` exige des labels identiques des deux côtés, or `up` n'a ni `route` ni `status`. Vérifié pendant une panne de base : les séries 503 existent mais l'expression est vide. Correction possible : `... and on(pod) rate(...)`.
- L'annotation de HighErrorRate applique `humanizePercentage` à une valeur déjà multipliée par 100 : le pourcentage affiché serait faux.

## 7. Limites liées à Minikube

- Un seul nœud : les 3 réplicas ne protègent pas d'une panne de machine, et le volume est local au nœud.
- Mémoire : la stack complète ne tient pas dans 3,9 Go. La limite du conteneur Minikube a été portée à 10 Go (`docker update --memory 10g --memory-swap 10g minikube`).
- Images chargées avec `minikube image load`, sans registry.
- Accès HTTPS : les navigateurs résolvent `*.localhost` vers `127.0.0.1`. L'addon ingress n'expose pas de Service `LoadBalancer`, `minikube tunnel` ne suffit donc pas. Utiliser, dans un terminal séparé :
  `sudo -E kubectl --context minikube port-forward -n ingress-nginx svc/ingress-nginx-controller 443:443`

## 8. Captures d'écran

Les captures d'écran sont dans le dossier `captures/`.
