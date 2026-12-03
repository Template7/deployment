<p>
  <img align="left" src="resource/readme/logo.png">
</p>

# Template7-Deployment

[![MIT License](https://img.shields.io/apm/l/atomic-design-ui.svg?)](https://github.com/tterb/atomic-design-ui/blob/master/LICENSEs)

Helm deployment of the [Template7 backend](https://github.com/Template7/backend), with
an optional log stack (Fluent Bit → OpenSearch).

<br/>

| Path | What |
|:-----|:-----|
| `backend/` | Chart for the backend API (needs Kubernetes 1.30+). Optionally runs a single PostgreSQL and Redis in the cluster for local use. |
| `backend/values.yaml` | Defaults, shaped for production: 2 replicas, external PostgreSQL/Redis, secrets from an existing Secret. |
| `backend/values/local.yaml` | Laptop cluster (OrbStack, Docker Desktop, kind): 1 replica, in-cluster PostgreSQL/Redis, NodePort 31080, Swagger on. |
| `logging/` | Values for the upstream Fluent Bit, OpenSearch and OpenSearch Dashboards charts. |

Never commit secrets: passwords, keys and certificates live in Kubernetes Secrets
(`.gitignore` refuses `*.key`, `*.pem`, `*.crt` and `secrets*.yaml`).

## Backend

### Local

```sh
helm upgrade --install backend ./backend -f ./backend/values/local.yaml -n template7 --create-namespace
kubectl -n template7 rollout status deploy/backend
# the admin account (once; asks for the password)
kubectl -n template7 exec -it deploy/backend -- ./backend create-admin --username <name>
```

The API is on http://localhost:31080 (Swagger: `/swagger/index.html`). The JWT secret and
the database/Redis passwords are generated into the Secret `backend-secrets` on the first
install and kept across upgrades.

### Other environments

Make a values file per environment (keep real ones out of git, or encrypt them) along these lines:

```yaml
image:
  tag: "99679a0"            # a commit or release tag, never latest
config:
  db:
    postgres:
      host: my-db.internal  # managed PostgreSQL 18
      sslMode: require
  cache:
    host: my-redis.internal:6379
  service:
    trustedProxies: ["10.0.0.0/8"] # your ingress / load balancer
secrets:
  existingSecret: backend-secrets
ingress:
  enabled: true
  className: nginx
  hosts:
    - host: api.example.com
      paths: [{ path: /, pathType: Prefix }]
  tls:
    - secretName: api-example-com-tls
      hosts: [api.example.com]
metrics:
  serviceMonitor:
    enabled: true           # with the Prometheus Operator
```

The Secret holds environment variables for the backend:

```sh
kubectl -n template7 create secret generic backend-secrets \
  --from-literal=T7_AUTH_JWTSECRET="$(openssl rand -hex 32)" \
  --from-literal=T7_DB_POSTGRES_PASSWORD='...' \
  --from-literal=T7_CACHE_PASSWORD='...'
```

(or the same keys from sealed-secrets / external-secrets). To rotate the JWT secret, put the
old one in `T7_AUTH_JWTPREVIOUSSECRETS` for one access-token lifetime.

### How it runs

| Topic | Behaviour |
|:------|:----------|
| Settings | `config` in the values becomes `T7_*` environment variables (`config.service.port` → `T7_SERVICE_PORT`) in a ConfigMap; anything left out keeps the image's `config/config.yaml` default. Changing it rolls the pods. |
| Migrations | Run at startup (`config.db.postgres.migrateOnStart`) under a PostgreSQL advisory lock, so replicas wait for each other. The startup probe allows 5 minutes. |
| Health | Startup and liveness: `/healthz`. Readiness: `/readyz` (checks PostgreSQL and Redis). |
| Shutdown | `preStop` waits 5s for endpoints to drop the pod, then the backend drains for up to 30s (grace period 45s). Rolling updates never go below the desired replicas. |
| Snowflake ids | `config.service.nodeId: -1` (default) leases a unique node id from Redis per pod, so any number of replicas is safe. |
| Metrics | Port 9090, on a separate `<release>-backend-metrics` Service only (not the public one); pods carry `prometheus.io/*` annotations; optional ServiceMonitor. |
| Security | Runs as uid 10001, non-root, read-only root filesystem, no capabilities, no service account token. |
| Availability | PodDisruptionBudget (minAvailable 1) when more than one replica; replicas spread over nodes. |

## Logging (optional)

Fluent Bit ships the API containers' JSON logs to OpenSearch (indices `backend-YYYY.MM.DD`).

```sh
helm repo add fluent https://fluent.github.io/helm-charts
helm repo add opensearch https://opensearch-project.github.io/helm-charts
kubectl create namespace logging
# OpenSearch admin password: 8+ chars, upper, lower, digit and symbol
kubectl -n logging create secret generic opensearch-admin --from-literal=password='<strong password>'

helm upgrade --install opensearch opensearch/opensearch --version 3.11.0 -n logging -f logging/opensearch/local.yaml
helm upgrade --install opensearch-dashboards opensearch/opensearch-dashboards --version 3.10.0 -n logging -f logging/opensearch-dashboards/local.yaml
helm upgrade --install fluent-bit fluent/fluent-bit --version 0.59.0 -n logging -f logging/fluent-bit/local.yaml

kubectl -n logging port-forward svc/opensearch-dashboards 5601   # log in as admin
```

The chart versions are pinned (fluent-bit 0.59.0 = Fluent Bit 5.2.1, opensearch 3.11.0 =
OpenSearch 3.10.1, opensearch-dashboards 3.10.0) so installs are repeatable. To move up, check
the charts' release notes, bump the `--version`s here and in the values files' headers together,
and keep OpenSearch and Dashboards on the same minor version.

The local OpenSearch uses its demo TLS certificate, so Fluent Bit doesn't verify it; for
anything shared, give OpenSearch a real certificate and mount its CA into Fluent Bit
(`tls.verify On`, `tls.ca_file`).
