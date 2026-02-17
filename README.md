# GKE Multi-Cluster Gateway Architecture

## Table of Contents

- [Overview](#overview)
- [What is GKE Multi-Cluster?](#what-is-gke-multi-cluster)
- [VPC Network Architecture](#vpc-network-architecture)
- [GKE Cluster Architecture](#gke-cluster-architecture)
- [Multi-Cluster Services (MCS)](#multi-cluster-services-mcs)
- [Multi-Cluster Gateway](#multi-cluster-gateway)
- [Application Architecture](#application-architecture)
- [Request Routing Deep Dive](#request-routing-deep-dive)
- [IAM and Security](#iam-and-security)
- [Deployment Guide](#deployment-guide)
- [Validation](#validation)

---

## Overview

This project deploys the **Cymbal Superstore** application across three GKE clusters in three Google Cloud regions using GKE multi-cluster networking. It demonstrates two key multi-cluster gateway patterns:

1. **Global External Gateway** — a single public IP that load-balances internet traffic to frontend pods across all regions
2. **Cross-Regional Internal Gateway** — internal L7 load balancers in each region that route VPC-internal traffic to backend API pods across all clusters

The architecture uses the Kubernetes Gateway API (not the legacy Ingress API) with GKE's multi-cluster GatewayClasses, Multi-Cluster Services (MCS) for cross-cluster service discovery, and GKE Fleet for cluster management.

```
                              Internet
                                 │
                                 ▼
                    ┌────────────────────────┐
                    │  Global External LB    │
                    │  (external-gateway)    │
                    │  34.x.x.x             │
                    └───────┬────┬────┬──────┘
                            │    │    │
              ┌─────────────┘    │    └─────────────┐
              ▼                  ▼                  ▼
     ┌────────────────┐ ┌────────────────┐ ┌────────────────┐
     │  gke-central   │ │  gke-east      │ │  gke-west      │
     │  us-central1   │ │  us-east1      │ │  us-west1      │
     │                │ │                │ │                │
     │  frontend x3   │ │  frontend x3   │ │  frontend x3   │
     │       │        │ │       │        │ │       │        │
     │  nginx proxy   │ │  nginx proxy   │ │  nginx proxy   │
     │    /api/ ──────┼─┼───────┼────────┼─┼───────┼────────│
     │       │        │ │       │        │ │       │        │
     │       ▼        │ │       ▼        │ │       ▼        │
     │  backend x3    │ │  backend x3    │ │  backend x3    │
     │       │        │ │       │        │ │       │        │
     └───────┼────────┘ └───────┼────────┘ └───────┼────────┘
             │                  │                  │
             └──────────────────┼──────────────────┘
                                ▼
                    ┌────────────────────────┐
                    │     Firestore          │
                    │  (nam5 multi-region)   │
                    │  inventory collection  │
                    └────────────────────────┘
```

---

## What is GKE Multi-Cluster?

GKE multi-cluster networking combines several Google Cloud features to create a unified service mesh across multiple GKE clusters:

### GKE Fleet

A **Fleet** is a grouping of GKE clusters that enables centralized management. When clusters are registered to a fleet (using `--fleet-project` at creation time), they gain access to fleet-level features like Multi-Cluster Services and Multi-Cluster Gateway. In this project, all three clusters (`gke-central`, `gke-east`, `gke-west`) are registered to the `${PROJECT_ID}` project fleet.

### Multi-Cluster Services (MCS)

MCS extends Kubernetes service discovery beyond a single cluster. When you create a `ServiceExport` in one cluster, the MCS controller automatically creates a corresponding `ServiceImport` in all other fleet member clusters. This gives every cluster a way to address and route traffic to services running in other clusters.

- **ServiceExport** — declares that a local `Service` should be discoverable across the fleet
- **ServiceImport** — automatically created by the MCS controller; represents a service that exists somewhere in the fleet
- **DNS** — MCS creates DNS records in the format `<service>.<namespace>.svc.clusterset.local` that resolve across all clusters

### Multi-Cluster Gateway

Multi-Cluster Gateway extends the Kubernetes Gateway API to work with `ServiceImport` backends instead of local `Service` backends. A single **config cluster** hosts the Gateway and HTTPRoute resources, while the GKE gateway controller programs load balancers that distribute traffic across pods in all fleet member clusters.

The **config cluster** (`gke-central`) is designated via `gcloud container fleet ingress enable --config-membership`. The gateway controller runs as a Google-managed service (not a pod in your cluster) and watches the config cluster for Gateway/HTTPRoute resources.

---

## VPC Network Architecture

All three clusters share a single custom-mode VPC (`vpc-mcg`) with carefully designed subnets.

### Node Subnets

| Region | Subnet Name | CIDR | Purpose |
|---|---|---|---|
| us-central1 | `mcg-subnet` | `10.10.0.0/20` | GKE node IPs (4,094 addresses) |
| us-east1 | `mcg-subnet` | `10.20.0.0/20` | GKE node IPs (4,094 addresses) |
| us-west1 | `mcg-subnet` | `10.30.0.0/20` | GKE node IPs (4,094 addresses) |

Pod and service CIDRs are **GCP-managed** (auto-allocated by GKE via `--enable-ip-alias` without explicit `--cluster-secondary-range-name`). GKE automatically creates secondary ranges on the subnet for pod and service IPs. This simplifies IP address management and avoids CIDR conflicts across regions.

### The Uniform Subnet Name Requirement

> **This is the single most critical networking prerequisite for the cross-regional internal gateway.**

The `gke-l7-cross-regional-internal-managed-mc` GatewayClass controller programs internal Application Load Balancers in each region specified in the Gateway's `addresses` field. When doing so, it looks up subnets **by name** — specifically, it takes the subnet name from the config cluster's region and searches for a subnet with that same name in every other region where it needs to create a forwarding rule.

**What goes wrong with region-specific subnet names:**

If your subnets are named `mcg-central-subnet-01` (us-central1), `mcg-east-subnet-01` (us-east1), and `mcg-west-subnet-01` (us-west1), the gateway controller does the following:

1. Reads the config cluster's (`gke-central`) subnet name: `mcg-central-subnet-01`
2. Tries to find `mcg-central-subnet-01` in us-east1 — **fails** (it's called `mcg-east-subnet-01`)
3. Tries to find `mcg-central-subnet-01` in us-west1 — **fails** (it's called `mcg-west-subnet-01`)
4. The gateway reports `Programmed: False` and the internal load balancers are never created

**The fix:** Name all node subnets identically across regions. GCP allows subnets in different regions within the same VPC to share a name, since they are uniquely identified by the combination of name + region. In this project, all three subnets are named `mcg-subnet`.

Since GCP subnets cannot be renamed, fixing this after initial deployment requires:
1. Deleting all GKE clusters (which use the subnets)
2. Deleting the old subnets
3. Creating new subnets with the uniform name
4. Recreating the GKE clusters

> **Note:** This constraint applies **only to the node subnets** that the GKE clusters use. Proxy-only subnets (described below) can have region-specific names because the gateway controller looks them up by `purpose` (GLOBAL_MANAGED_PROXY), not by name.

### Proxy-Only Subnets

The cross-regional internal gateway uses **Envoy-based proxies** deployed by Google into special proxy-only subnets. These subnets must have the purpose `GLOBAL_MANAGED_PROXY` and role `ACTIVE`. One is required per region where the internal gateway will have an IP address.

| Region | Subnet Name | CIDR | Purpose |
|---|---|---|---|
| us-central1 | `mcg-central-proxy-only` | `10.128.0.0/23` | Envoy proxy instances (510 addresses) |
| us-east1 | `mcg-east-proxy-only` | `10.129.0.0/23` | Envoy proxy instances (510 addresses) |
| us-west1 | `mcg-west-proxy-only` | `10.130.0.0/23` | Envoy proxy instances (510 addresses) |

These subnets are created with:
```bash
gcloud compute networks subnets create <name> \
    --network=vpc-mcg \
    --region=<region> \
    --range=<cidr> \
    --purpose=GLOBAL_MANAGED_PROXY \
    --role=ACTIVE
```

Traffic flow through the proxy-only subnet: when a client in the VPC sends a request to the internal gateway's IP (e.g., `10.10.0.6`), the request is handled by an Envoy proxy instance running in the proxy-only subnet for that region. The Envoy proxy terminates the L7 connection, evaluates the HTTPRoute rules, and forwards the request to the appropriate backend pod.

### IP Address Summary

```
VPC: vpc-mcg (custom subnet mode)

Node Subnets:
  10.10.0.0/20  mcg-subnet  us-central1  (GKE nodes + auto-allocated pod/service ranges)
  10.20.0.0/20  mcg-subnet  us-east1     (GKE nodes + auto-allocated pod/service ranges)
  10.30.0.0/20  mcg-subnet  us-west1     (GKE nodes + auto-allocated pod/service ranges)

Proxy-Only Subnets:
  10.128.0.0/23  mcg-central-proxy-only  us-central1  (Envoy proxies for internal LB)
  10.129.0.0/23  mcg-east-proxy-only     us-east1     (Envoy proxies for internal LB)
  10.130.0.0/23  mcg-west-proxy-only     us-west1     (Envoy proxies for internal LB)

Internal Gateway VIPs (allocated from node subnets):
  10.10.0.6  us-central1  (internal-cross-region-gateway)
  10.20.0.6  us-east1     (internal-cross-region-gateway)
  10.30.0.6  us-west1     (internal-cross-region-gateway)
```

### Firewall Rules

| Rule | Direction | Source Ranges | Protocol | Tags | Purpose |
|---|---|---|---|---|---|
| `vpc-mcg-allow-health-checks` | INGRESS | `130.211.0.0/22`, `35.191.0.0/16` | TCP (all ports) | `gke-cluster` | Google health check probers must reach pods for both external and internal load balancers |

The source ranges `130.211.0.0/22` and `35.191.0.0/16` are Google's health check prober IP ranges. Without this firewall rule, the load balancers will mark all backends as unhealthy and the gateways will return 502 errors.

---

## GKE Cluster Architecture

### Cluster Summary

| Cluster | Zone | Role | Nodes | Machine Type |
|---|---|---|---|---|
| `gke-central` | us-central1-a | Config cluster | 3 | n2-standard-2 |
| `gke-east` | us-east1-b | Member cluster | 3 | n2-standard-2 |
| `gke-west` | us-west1-a | Member cluster | 3 | n2-standard-2 |

### Key Cluster Features

**Networking:**
- **Private nodes** — cluster nodes have internal IPs only; no public IPs are assigned
- **Master authorized networks** — API server access restricted to `172.16.1.2/32`
- **DNS endpoint access** — enabled (`--enable-dns-access`) to allow kubectl access without being on the authorized networks CIDR (uses `gcloud container clusters get-credentials --dns-endpoint`)
- **Dataplane V2** — Cilium-based networking with eBPF for network policy, metrics, and flow observability
- **IP aliases** — native VPC pod networking (no IP masquerading)

**Security:**
- **Workload Identity** — `PROJECT_ID.svc.id.goog` pool enables pods to authenticate as GCP service accounts
- **Shielded nodes** — integrity monitoring enabled

**Gateway API:**
- **Gateway API standard** — enabled via `--gateway-api=standard`, which installs the Gateway API CRDs and allows GKE to provision load balancers from Gateway resources

**Fleet:**
- **Fleet registration** — all clusters registered via `--fleet-project` at creation time, which automatically creates fleet memberships

**Observability:**
- **Managed Prometheus** — enabled for metrics collection
- **Cloud Logging** — SYSTEM and WORKLOAD logs
- **Cloud Monitoring** — comprehensive metrics (SYSTEM, STORAGE, POD, DEPLOYMENT, etc.)

### The Config Cluster

The config cluster (`gke-central` in us-central1) has a special role: it is where the multi-cluster gateway controller watches for Gateway and HTTPRoute resources. The controller is a Google-managed service that reads the Gateway API resources from the config cluster and programs the underlying GCP load balancers.

The config cluster membership is set with:
```bash
gcloud container fleet ingress enable \
    --config-membership=projects/${PROJECT_ID}/locations/us-central1/memberships/gke-central
```

Gateway and HTTPRoute resources are applied **only** to the config cluster. The controller takes care of programming load balancers that span all fleet member clusters — you do not need to create gateway resources on the other clusters.

---

## Multi-Cluster Services (MCS)

MCS is the service discovery layer that makes services in one cluster addressable from other clusters and from the multi-cluster gateway.

### How MCS Works

1. **ServiceExport** is created on each cluster alongside the regular Kubernetes `Service`:
   ```yaml
   apiVersion: net.gke.io/v1
   kind: ServiceExport
   metadata:
     name: backend
     namespace: cymbal-superstore
   ```

2. The **MCS controller** (Google-managed, runs per fleet) detects the export and creates a `ServiceImport` resource on every cluster in the fleet. The ServiceImport aggregates the endpoints from all clusters that export the same service name+namespace.

3. **DNS records** are automatically created:
   - `backend.cymbal-superstore.svc.clusterset.local` resolves to a virtual IP that load-balances across all clusters
   - This hostname is used by the internal HTTPRoute

4. The **multi-cluster gateway controller** uses ServiceImport as its backend target:
   ```yaml
   backendRefs:
   - group: net.gke.io
     kind: ServiceImport   # not Service
     name: frontend
     port: 80
   ```

### ServiceExport/ServiceImport in This Project

| Service | Namespace | Exported From | Port |
|---|---|---|---|
| `frontend` | cymbal-superstore | All 3 clusters | 80 |
| `backend` | cymbal-superstore | All 3 clusters | 8000 |

Each service has the same name and namespace on all clusters. MCS requires this — it merges endpoints based on name+namespace. The resulting ServiceImport represents 9 frontend pods (3 per cluster) and 9 backend pods (3 per cluster).

### Required IAM for MCS

The MCS importer service account needs `roles/compute.networkViewer` to resolve network information across clusters:

```bash
gcloud projects add-iam-policy-binding ${PROJECT_ID} \
    --member="serviceAccount:${PROJECT_ID}.svc.id.goog[gke-mcs/gke-mcs-importer]" \
    --role="roles/compute.networkViewer"
```

---

## Multi-Cluster Gateway

The Gateway API provides a standardized, role-oriented model for configuring load balancers. GKE extends the Gateway API with multi-cluster GatewayClasses that work with ServiceImport backends.

### GatewayClasses

GKE provides several built-in GatewayClasses. This project uses two multi-cluster classes:

#### `gke-l7-global-external-managed-mc`

**What it does:** Creates a Google Cloud global external Application Load Balancer that distributes internet traffic across pods in multiple clusters.

**How it works:**
- Programs a single global anycast IP address
- Uses Google's global load balancing infrastructure (not an in-cluster proxy)
- Routes traffic to the nearest healthy cluster based on client location
- Backend health is determined by Google health check probers hitting the pods directly

**In this project:** Used by `external-gateway` to expose the frontend at a public IP.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: external-gateway
  namespace: cymbal-superstore
spec:
  gatewayClassName: gke-l7-global-external-managed-mc
  listeners:
  - name: http
    protocol: HTTP
    port: 80
    allowedRoutes:
      kinds:
      - kind: HTTPRoute
```

#### `gke-l7-cross-regional-internal-managed-mc`

**What it does:** Creates internal Application Load Balancers across multiple regions, providing L7 routing for VPC-internal traffic to multi-cluster backends.

**How it works:**
- Creates one internal forwarding rule per region specified in the `addresses` field
- Each regional IP is allocated from the node subnet in that region
- Uses Envoy proxies running in the proxy-only subnets to handle L7 routing
- Requires the **uniform subnet name** — looks up the config cluster's subnet by name in each region
- Requires **proxy-only subnets** with `GLOBAL_MANAGED_PROXY` purpose in each region

**In this project:** Used by `internal-cross-region-gateway` to provide internal backend API access across all regions.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: internal-cross-region-gateway
  namespace: cymbal-superstore
spec:
  gatewayClassName: gke-l7-cross-regional-internal-managed-mc
  addresses:
  - type: networking.gke.io/ephemeral-ipv4-address/us-central1
    value: "us-central1"
  - type: networking.gke.io/ephemeral-ipv4-address/us-east1
    value: "us-east1"
  - type: networking.gke.io/ephemeral-ipv4-address/us-west1
    value: "us-west1"
  listeners:
  - name: http
    protocol: HTTP
    port: 8000
    allowedRoutes:
      kinds:
      - kind: HTTPRoute
```

The `addresses` field is unique to this GatewayClass. Each entry requests an ephemeral IP in the specified region. The gateway controller allocates IPs from the node subnet (`mcg-subnet`) in each region.

### HTTPRoutes

#### External HTTPRoute

Routes all HTTP traffic from the external gateway to the frontend ServiceImport:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: external-httproute
  namespace: cymbal-superstore
spec:
  parentRefs:
  - name: external-gateway
  rules:
  - backendRefs:
    - group: net.gke.io
      kind: ServiceImport
      name: frontend
      port: 80
```

No path matching or hostname filtering — all requests to the external gateway are sent to frontend pods. The global load balancer selects the nearest healthy pod based on the client's geographic location.

#### Internal HTTPRoute

Routes `/api`-prefixed requests from the internal gateway to the backend ServiceImport:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: internal-backend-route
  namespace: cymbal-superstore
spec:
  parentRefs:
  - name: internal-cross-region-gateway
  hostnames:
  - "backend.cymbal-superstore.svc.clusterset.local"
  rules:
  - matches:
    - path:
        type: PathPrefix
        value: /api
    backendRefs:
    - group: net.gke.io
      kind: ServiceImport
      name: backend
      port: 8000
```

Key details:
- **hostname** — only requests with `Host: backend.cymbal-superstore.svc.clusterset.local` are matched. Requests without this header (or with a different host) are rejected with "fault filter abort".
- **path prefix** — only `/api` and `/api/*` paths are routed. The full path (including `/api`) is forwarded to the backend — the gateway does NOT strip the prefix.
- The backend Express app mounts routes at both `/` and `/api` to handle requests from both direct service access and through the gateway.

### Health Check Policies

GKE multi-cluster gateways need custom health checks because the default Google health check may not match the application's health endpoint. HealthCheckPolicy resources tell the load balancer how to probe backends:

```yaml
apiVersion: networking.gke.io/v1
kind: HealthCheckPolicy
metadata:
  name: backend-health-check
  namespace: cymbal-superstore
spec:
  default:
    checkIntervalSec: 15
    timeoutSec: 5
    healthyThreshold: 1
    unhealthyThreshold: 2
    config:
      type: HTTP
      httpHealthCheck:
        port: 8000
        requestPath: /health
  targetRef:
    group: net.gke.io
    kind: ServiceImport
    name: backend
```

| Policy | Target | Port | Path | Interval |
|---|---|---|---|---|
| `backend-health-check` | ServiceImport/backend | 8000 | `/health` | 15s |
| `frontend-health-check` | ServiceImport/frontend | 80 | `/` | 15s |

These policies are applied on the config cluster and affect how Google's health check probers test the pods. The probers send requests from the `130.211.0.0/22` and `35.191.0.0/16` ranges — the `vpc-mcg-allow-health-checks` firewall rule must allow this traffic.

---

## Application Architecture

The Cymbal Superstore application has two tiers: a React frontend served by nginx, and a Node.js/Express backend API backed by Firestore.

### Frontend

| Property | Value |
|---|---|
| Image | `gcr.io/${PROJECT_ID}/cymbal-superstore-frontend:v5` |
| Runtime | nginx 1.23 (Alpine) serving a React SPA build |
| Port | 80 |
| Replicas | 3 per cluster (9 total) |

The frontend is a **React single-page application** built with Create React App. The production build is a set of static HTML/CSS/JS files served by nginx. The app has two routes:

- `/` — Homepage with product categories, deals, and a "New Arrivals" link
- `/newproducts` — New Arrivals page that fetches and displays recently added products

**nginx configuration:**

```nginx
server {
  listen 80;
  server_name localhost;

  root /usr/share/nginx/html;
  index index.html;

  resolver kube-dns.kube-system.svc.cluster.local valid=5s;
  set $backend "backend.cymbal-superstore.svc.cluster.local";

  location /api/ {
    rewrite ^/api/(.*) /$1 break;
    proxy_pass http://$backend:8000;
    proxy_set_header Host $host;
  }

  location / {
    try_files $uri $uri/ /index.html;
  }
}
```

The nginx config does two things:

1. **`/api/*` — reverse proxy to backend:** Requests matching `/api/` are proxied to the backend ClusterIP service (`backend.cymbal-superstore.svc.cluster.local:8000`). The `rewrite` directive strips the `/api/` prefix before forwarding (e.g., `/api/newproducts` becomes `/newproducts` at the backend). A variable (`$backend`) is used for the upstream hostname so that nginx resolves it at request time via the kube-dns resolver, preventing startup failures if the backend isn't ready yet.

2. **`/` — SPA fallback:** All other requests try to serve a static file first. If no file matches, nginx serves `index.html`, which loads the React app. This is the standard pattern for client-side routing in single-page applications — React Router handles the URL in the browser.

### Backend

| Property | Value |
|---|---|
| Image | `gcr.io/${PROJECT_ID}/cymbal-superstore-backend:v3` |
| Runtime | Node.js 20 + Express.js |
| Port | 8000 (configured via `PORT` env var) |
| Replicas | 3 per cluster (9 total) |
| Service Account | `cymbal-backend-ksa` (Workload Identity) |

The backend is an Express.js API server that connects to Firestore. Routes are mounted at both `/` and `/api` using an Express Router, so the same handlers are reachable as `/products` (direct service access) and `/api/products` (through the internal gateway, which prefixes `/api`).

**API Endpoints:**

| Method | Path | Description |
|---|---|---|
| GET | `/` or `/api` | API welcome message |
| GET | `/health` or `/api/health` | Health check (`ok`) |
| GET | `/products` or `/api/products` | All products from Firestore `inventory` collection |
| GET | `/products/:id` or `/api/products/:id` | Single product by Firestore document ID |
| GET | `/newproducts` or `/api/newproducts` | Products added in the last 7 days with quantity > 0 |

**Firestore integration:**
- Uses `@google-cloud/firestore` client library
- Authenticates via Workload Identity (no API keys or service account JSON files)
- On startup, seeds the `inventory` collection with ~34 products (24 "old" products with timestamps 3-12 months ago, 8 "new" products with timestamps in the last 7 days, and 2 out-of-stock new products)
- The `/newproducts` query uses a Firestore compound query: `where("timestamp", ">", 7_days_ago).limit(30)`, then client-side filters out items with `quantity === 0`

**Workload Identity chain:**

```
Pod (cymbal-backend-ksa) ──► GCP SA (cymbal-backend-sa@${PROJECT_ID}.iam.gserviceaccount.com)
                                          │
                                          ▼
                                  roles/datastore.user
                                          │
                                          ▼
                                  Firestore (default database)
```

The Kubernetes service account `cymbal-backend-ksa` is annotated with `iam.gke.io/gcp-service-account=cymbal-backend-sa@${PROJECT_ID}.iam.gserviceaccount.com`. GKE's Workload Identity federation allows the pod to authenticate as this GCP service account, which has the `roles/datastore.user` IAM role granting Firestore read/write access.

### Firestore

| Property | Value |
|---|---|
| Mode | Native (not Datastore mode) |
| Location | nam5 (US multi-region) |
| Database | (default) |
| Collection | `inventory` |
| Documents | ~34 products |

The Firestore database is in **Native mode** (the Firestore client library requires this). The `nam5` location provides multi-region durability across the US. All three backend deployments across all clusters read and write to the same Firestore database, ensuring data consistency.

---

## Request Routing Deep Dive

### External Traffic Flow: Browser to Frontend

This is the path when a user visits the Cymbal Superstore in their browser:

```
User's Browser
      │
      │  HTTP GET http://34.x.x.x/
      ▼
Google Global External Application Load Balancer
(programmed by external-gateway via gke-l7-global-external-managed-mc)
      │
      │  Selects nearest healthy frontend pod based on client geo-location
      │  Backend = ServiceImport "frontend" (9 pods across 3 clusters)
      ▼
frontend pod (nginx on port 80)
      │
      │  try_files: serves /usr/share/nginx/html/index.html
      ▼
Browser receives HTML + React JS bundle
      │
      │  React app renders the Homepage component
      ▼
User sees the Cymbal Superstore homepage
```

The global external load balancer is **anycast** — the IP `34.x.x.x` is advertised from all Google edge locations worldwide. A user in New York is likely routed to `gke-east`, while a user in Los Angeles hits `gke-west`. This is automatic, based on Google's global network and the health status of backend pods.

### API Traffic Flow: New Arrivals Page

When the user clicks "New Arrivals" on the homepage:

```
Browser (on /newproducts page)
      │
      │  React component mounts, calls fetch("/api/newproducts")
      ▼
Google Global External Application Load Balancer
      │
      │  Routes to a frontend pod (same load balancer, same backend pool)
      ▼
frontend pod nginx
      │
      │  location /api/ matches
      │  rewrite: /api/newproducts → /newproducts
      │  proxy_pass to backend.cymbal-superstore.svc.cluster.local:8000
      ▼
backend pod (Express.js on port 8000)
      │
      │  router.get("/newproducts") handler executes
      │  Queries Firestore: inventory where timestamp > (now - 7 days), limit 30
      │  Filters: quantity > 0
      ▼
Firestore (nam5)
      │
      │  Returns matching documents
      ▼
backend pod
      │
      │  Returns JSON array of products
      ▼
frontend pod nginx
      │
      │  Proxies JSON response back to client
      ▼
Browser
      │
      │  React renders product cards with images and prices
      ▼
User sees New Arrivals products
```

**Key detail:** The API request goes through the **external** gateway to a frontend pod, which then proxies to a backend pod **within the same cluster** via the Kubernetes ClusterIP service. The nginx resolver uses `backend.cymbal-superstore.svc.cluster.local` — this is the cluster-local service, NOT the multi-cluster `clusterset.local` hostname. This means the frontend always talks to backend pods in its own cluster for browser-initiated API calls.

### Internal Traffic Flow: Cross-Regional Gateway

The internal cross-region gateway enables **service-to-service** communication across regions from within the VPC. This is the path when a VPC-internal client (another service, a VM, a Cloud Run instance, etc.) calls the backend API through the internal gateway:

```
VPC-internal client (e.g., a service in us-east1)
      │
      │  HTTP GET http://10.20.0.6:8000/api/newproducts
      │  Host: backend.cymbal-superstore.svc.clusterset.local
      ▼
Regional Internal Application Load Balancer (us-east1)
(programmed by internal-cross-region-gateway via gke-l7-cross-regional-internal-managed-mc)
      │
      │  Envoy proxy in mcg-east-proxy-only subnet handles L7 routing
      │  Matches: Host header = backend.cymbal-superstore.svc.clusterset.local
      │  Matches: PathPrefix = /api
      │  Backend = ServiceImport "backend" (9 pods across 3 clusters)
      │  Selects a healthy backend pod (locality-aware, prefers same region)
      ▼
backend pod (Express.js on port 8000)
      │
      │  Receives request as /api/newproducts
      │  app.use("/api", router) matches → router.get("/newproducts")
      ▼
Firestore query → JSON response → back through Envoy → back to client
```

**Why this matters:**

1. **Single hostname for all regions** — Internal clients use `backend.cymbal-superstore.svc.clusterset.local` regardless of which region they're in. Each region has its own internal IP (10.10.0.6, 10.20.0.6, 10.30.0.6), but DNS resolves to the local region's IP.

2. **Locality-aware routing** — The internal load balancer prefers backend pods in the same region, reducing latency. If all local pods are unhealthy, it spills over to other regions.

3. **L7 routing** — Unlike a simple L4 load balancer, the internal gateway can route based on HTTP path, headers, and hostname. This enables sophisticated routing like canary deployments, traffic splitting, or URL-based routing across services.

4. **VPC-scoped** — These IPs are private (10.x.x.x), accessible only from within the VPC. This is the intended pattern for internal microservice communication.

### Traffic Path Comparison

| Aspect | External Gateway | Internal Cross-Region Gateway |
|---|---|---|
| GatewayClass | `gke-l7-global-external-managed-mc` | `gke-l7-cross-regional-internal-managed-mc` |
| Scope | Internet-facing | VPC-internal only |
| IP Type | Single global anycast public IP | One private IP per region |
| Load Balancer | Global external ALB | Regional internal ALBs |
| Backend | ServiceImport/frontend (port 80) | ServiceImport/backend (port 8000) |
| Routing | All paths → frontend | `/api` prefix + hostname match → backend |
| Client Routing | Geo-based (nearest Google edge) | Region-based (local VIP) |
| Requires Proxy-Only Subnet | No | Yes (GLOBAL_MANAGED_PROXY) |
| Requires Uniform Subnet Name | No | **Yes** |
| Health Checks | Google probers → pod port 80 `/` | Google probers → pod port 8000 `/health` |

---

## IAM and Security

### IAM Bindings

| Service Account | Role | Purpose |
|---|---|---|
| `${PROJECT_ID}.svc.id.goog[gke-mcs/gke-mcs-importer]` | `roles/compute.networkViewer` | MCS importer needs to read network metadata to resolve ServiceImports across clusters |
| `service-PROJECT_NUMBER@gcp-sa-multiclusteringress.iam.gserviceaccount.com` | `roles/container.admin` | Multi-cluster gateway controller needs full access to manage GKE resources across all fleet clusters |
| `cymbal-backend-sa@${PROJECT_ID}.iam.gserviceaccount.com` | `roles/datastore.user` | Backend pods authenticate as this SA via Workload Identity to read/write Firestore |

### Network Security

- **Private clusters** — nodes have no public IPs; egress is via Cloud NAT or Private Google Access
- **Master authorized networks** — control plane API access restricted to `172.16.1.2/32`
- **DNS endpoint** — alternative kubectl access method that bypasses master authorized networks restrictions; use `gcloud container clusters get-credentials --dns-endpoint`
- **Firewall rules** — only Google health check probers are explicitly allowed; all other traffic follows GCP's default deny ingress rule

---

## Deployment Guide

### Prerequisites

- Google Cloud project with billing enabled
- `gcloud` CLI authenticated with an account that has Owner or equivalent permissions
- `kubectl` installed
- `docker` installed (for building container images)
- Firestore database created in Native mode, nam5 location, (default) database name
- GCP service account `cymbal-backend-sa` with `roles/datastore.user`

### Required GCP APIs

```bash
gcloud services enable \
    container.googleapis.com \
    compute.googleapis.com \
    gkehub.googleapis.com \
    multiclusterservicediscovery.googleapis.com \
    multiclusteringress.googleapis.com \
    trafficdirector.googleapis.com \
    dns.googleapis.com \
    cloudresourcemanager.googleapis.com \
    monitoring.googleapis.com \
    logging.googleapis.com
```

### Step-by-Step Deployment

**1. Create infrastructure (VPC, subnets, GKE clusters):**
```bash
bash create-gke-cluster.sh
```
This creates the VPC `vpc-mcg`, the `mcg-subnet` in all 3 regions, and all 3 GKE clusters registered to the fleet.

**2. Configure multi-cluster networking:**
```bash
bash setup-multicluster.sh
```
This enables MCS, configures the gateway controller with gke-central as the config cluster, grants IAM roles, creates proxy-only subnets, and creates the health check firewall rule.

**3. Get cluster credentials (via DNS endpoint):**
```bash
gcloud container clusters get-credentials gke-central --zone=us-central1-a --project=${PROJECT_ID} --dns-endpoint
gcloud container clusters get-credentials gke-east --zone=us-east1-b --project=${PROJECT_ID} --dns-endpoint
gcloud container clusters get-credentials gke-west --zone=us-west1-a --project=${PROJECT_ID} --dns-endpoint
```

**4. Create Workload Identity service accounts:**
```bash
for ctx in gke_${PROJECT_ID}_us-central1-a_gke-central gke_${PROJECT_ID}_us-east1-b_gke-east gke_${PROJECT_ID}_us-west1-a_gke-west; do
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/namespace.yaml
  kubectl --context $ctx -n cymbal-superstore create serviceaccount cymbal-backend-ksa --dry-run=client -o yaml | kubectl --context $ctx apply -f -
  kubectl --context $ctx -n cymbal-superstore annotate serviceaccount cymbal-backend-ksa \
      iam.gke.io/gcp-service-account=cymbal-backend-sa@${PROJECT_ID}.iam.gserviceaccount.com --overwrite
done
```

**5. Deploy application workloads to all clusters:**
```bash
for ctx in gke_${PROJECT_ID}_us-central1-a_gke-central gke_${PROJECT_ID}_us-east1-b_gke-east gke_${PROJECT_ID}_us-west1-a_gke-west; do
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/namespace.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/backend-deployment.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/backend-service.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/backend-service-export.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/frontend-deployment.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/frontend-service.yaml
  kubectl --context $ctx apply -f cymbal-superstore-k8s/k8s/frontend-service-export.yaml
done
```

**6. Apply gateway resources on the config cluster:**
```bash
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central apply -f cymbal-superstore-k8s/k8s/external-gateway.yaml
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central apply -f cymbal-superstore-k8s/k8s/external-httproute.yaml
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central apply -f cymbal-superstore-k8s/k8s/internal-gateway.yaml
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central apply -f cymbal-superstore-k8s/k8s/internal-httproute.yaml
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central apply -f cymbal-superstore-k8s/k8s/health-check-policy.yaml
```

**7. Wait for gateways to program (2-5 minutes):**
```bash
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central -n cymbal-superstore get gateway --watch
```

---

## Validation

### Infrastructure Validation

```bash
bash multicluster-validate.sh
```

This script checks 43 items including VPC, subnets, proxy-only subnets, clusters, fleet memberships, MCS, gateway config, IAM, and firewall rules.

### Gateway Validation

```bash
# Both gateways should show Programmed: True
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central -n cymbal-superstore get gateway

# External gateway should have a public IP
# Internal gateway should show IPs in all 3 regions
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central -n cymbal-superstore \
    get gateway internal-cross-region-gateway -o jsonpath='{range .status.addresses[*]}{.value}{"\n"}{end}'
```

### Application Validation

```bash
# All pods Running on all clusters
for ctx in gke_${PROJECT_ID}_us-central1-a_gke-central gke_${PROJECT_ID}_us-east1-b_gke-east gke_${PROJECT_ID}_us-west1-a_gke-west; do
  echo "=== $ctx ==="
  kubectl --context $ctx -n cymbal-superstore get pods
done

# External gateway serves the frontend
curl http://<EXTERNAL_GATEWAY_IP>/

# API proxy works through the external gateway
curl http://<EXTERNAL_GATEWAY_IP>/api/newproducts
```

### Internal Gateway Validation

Test from inside a pod to verify the internal cross-region gateway routes traffic across all 3 regions:

```bash
kubectl --context gke_${PROJECT_ID}_us-central1-a_gke-central -n cymbal-superstore \
    exec deployment/backend -- sh -c '
for ip in 10.10.0.6 10.20.0.6 10.30.0.6; do
  echo "=== $ip ==="
  curl -s -H "Host: backend.cymbal-superstore.svc.clusterset.local" http://$ip:8000/api/health
  echo
done
'
```

All three IPs should return `ok`, confirming the internal gateway is routing to backend pods across all regions.
