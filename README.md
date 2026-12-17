<p>
  <img align="left" src="resource/readme/logo.png">
</p>

# Template7-Deployment

Helm deployment of the [Template7 backend](https://github.com/Template7/backend), with
an optional log stack (Fluent Bit → Loki → Grafana).

<br/>

| Path | What |
|:-----|:-----|
| `backend/` | Chart for the backend API (needs Kubernetes 1.30+). Optionally runs a single PostgreSQL and Redis in the cluster for local use. |
| `backend/values.yaml` | Defaults, shaped for production: 2 replicas, external PostgreSQL/Redis, the backend release the chart's `appVersion` names. |
| `backend/values/local.yaml` | Laptop cluster (OrbStack, Docker Desktop, kind): 1 replica, in-cluster PostgreSQL/Redis, NodePort 31080, Swagger on. |
| `chatbot/` | Chart for the [assistant](https://github.com/Template7/chatbot): one replica (conversations live in memory), Claude or Gemini (`provider`), the API key from a Secret you create. |
| `chatbot/values/local.yaml` | Laptop cluster: a locally built image, on http://localhost:8090 where the user app's dev server forwards `/chat`. |
| `logging/` | Values for the upstream Fluent Bit, Loki and Grafana charts. |

Never commit secrets: passwords, keys and certificates live in Kubernetes Secrets
(`.gitignore` refuses `*.key`, `*.pem`, `*.crt` and `secrets*.yaml`).

## Backend

### Local

```sh
# the admin signs in with Google: see "The admin account" in the backend's README
helm upgrade --install backend ./backend -f ./backend/values/local.yaml -n template7 --create-namespace \
  --set config.auth.google.clientId=<OAuth client id> \
  --set 'config.auth.google.adminEmails={you@gmail.com}'
kubectl -n template7 rollout status deploy/backend
# the admin account (once)
kubectl -n template7 exec deploy/backend -- ./backend create-admin --username <name>
```

The API is on http://localhost:31080 (Swagger: `/swagger/index.html`). The JWT secret and
the database/Redis passwords are generated into the Secret `backend-secrets` on the first
install and kept across upgrades.

### Other environments

Make a values file per environment (keep real ones out of git, or encrypt them) along these lines:

```yaml
image:
  tag: "v2.0.3"             # optional: the chart's appVersion by default; never latest
config:
  auth:
    google:
      clientId: 1234567890-abc.apps.googleusercontent.com
      adminEmails: [you@gmail.com]
  db:
    postgres:
      host: my-db.internal  # managed PostgreSQL 18
      sslMode: require
  cache:
    host: my-redis.internal:6379
  service:
    trustedProxies: ["10.0.0.0/8"] # your ingress / load balancer and the frontend's nginx pods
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
old one in `T7_AUTH_JWTPREVIOUSSECRETS` for one access-token lifetime, then
`kubectl -n template7 rollout restart deploy/backend`: pods don't see an existing Secret change
on their own (a Secret the chart creates rolls them).

Use `existingSecret` with Argo CD, Flux or `helm template`: without a live cluster to look
the old values up in, the chart would generate a new JWT secret and passwords on every render.

**Trusted proxies matter.** The backend limits failed logins per client IP. Unless
`config.service.trustedProxies` lists every proxy in front of it (ingress, load balancer,
the frontend's nginx), all clients appear as the proxy, share its limits, and a few failed
logins lock everyone out.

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

## Chatbot (optional)

The assistant calls the backend with each user's own token, so it needs only the backend's
address and a model API key: `ANTHROPIC_API_KEY` with `provider: claude`, `GEMINI_API_KEY`
with `provider: gemini` (the local profile's choice). It publishes no image yet: build one locally.

```sh
docker build -t template7-chatbot:local <path to the chatbot checkout>
kubectl -n template7 create secret generic chatbot-secrets --from-literal=GEMINI_API_KEY=AIza...
# backendUrl: the backend chart's service and its service.port
helm upgrade --install chatbot ./chatbot -f ./chatbot/values/local.yaml -n template7 \
  --set backendUrl=http://backend:8080
```

The pod waits (`CreateContainerConfigError`) until the Secret exists. Conversations and rate
limits live in the pod's memory, so the chart allows one replica and replaces it with
`Recreate`; a restart forgets open conversations.

## Logging (optional)

Fluent Bit ships the API containers' logs to Loki; Grafana is the UI. Loki indexes only a few
labels (`job`, `namespace`, `pod`, `level`) and keeps the JSON lines compressed, so it needs a
fraction of the memory and disk of a full-text index.

```sh
helm repo add fluent https://fluent.github.io/helm-charts
helm repo add grafana-community https://grafana-community.github.io/helm-charts
kubectl create namespace logging
kubectl -n logging create secret generic grafana-admin \
  --from-literal=user=admin --from-literal=password="$(openssl rand -hex 16)"

helm upgrade --install loki grafana-community/loki --version 21.6.5 -n logging -f logging/loki/local.yaml
helm upgrade --install grafana grafana-community/grafana --version 14.7.1 -n logging -f logging/grafana/local.yaml
helm upgrade --install fluent-bit fluent/fluent-bit --version 0.59.0 -n logging -f logging/fluent-bit/local.yaml

kubectl -n logging get secret grafana-admin -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n logging port-forward svc/grafana 3000:80   # http://localhost:3000, Explore → Loki
```

To sign in to Grafana with Google only (no password login, one allowed account), add
`http://localhost:3000/login/google` to the **Authorized redirect URIs** of a Google OAuth client
of type *Web application*, then:

```bash
kubectl -n logging create configmap grafana-google \
  --from-literal=client-id=<client id> --from-literal=admin-email=<you@gmail.com>   # lower case
read -rs S && printf %s "$S" | kubectl -n logging create secret generic grafana-google \
  --from-file=client-secret=/dev/stdin; unset S   # paste the client secret, press Enter
helm upgrade --install grafana grafana-community/grafana --version 14.7.1 -n logging \
  -f logging/grafana/local.yaml -f logging/grafana/google.yaml
```

Loki itself has no login: anything inside the cluster can read it.

Queries (LogQL):

```logql
{job="backend", namespace="template7"}                          # everything
{job="backend", level="error"}                                  # errors, any namespace
{job="backend"} | json | traceId="0cde7900-..."                 # one request
{job="backend"} | json | userId="..." | line_format "{{.msg}}"  # one user, messages only
```

The chart versions are pinned (fluent-bit 0.59.0 = Fluent Bit 5.2.1, loki 21.6.5 = Loki 3.7.11,
grafana 14.7.1 = Grafana 13.3.2) so installs are repeatable. To move up, check the charts' release
notes and bump the `--version`s here and in the values files' headers together.

For production: give Loki object storage (`loki.storage`: S3, GCS or Azure) and a retention that
fits, persist or provision Grafana's dashboards, and put Grafana behind your ingress and login.
