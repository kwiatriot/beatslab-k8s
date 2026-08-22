# CKA Homelab: Services, DNS, kube-proxy, and Ingress/Gateway API Practice

Runbook for the "Services and Networking" corner of the CKA syllabus — how a
ClusterIP actually gets traffic to a pod, Service DNS variants, and both
Ingress and Gateway API as north-south entry points — run against the 3
control-plane / 4 worker cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md).

Most of this is `kubectl`-only, but **step 6 needs SSH to a node** — the
iptables rules kube-proxy writes are host-level state, not visible through
the API. Everything else can run from your workstation kubeconfig or
`k8s-server-1`.

```bash
kubectl get nodes   # sanity check before starting — expect 7 nodes Ready
```

## Checklist

**Services, Endpoints, DNS, kube-proxy**
- [ ] Inspect kube-proxy mode: `kubectl logs -n kube-system <kube-proxy-pod> | grep 'Using'`
- [ ] Create a Service and inspect its Endpoints: `kubectl get endpoints myservice`
- [ ] Manually add/remove a pod label to see it enter/leave the Endpoints list in real time
- [ ] Create a headless Service for a StatefulSet — resolve individual pod DNS from inside a pod
- [ ] Create an ExternalName Service pointing to `example.com` — resolve it from inside a pod
- [ ] Inspect iptables rules for a Service: `sudo iptables -t nat -L KUBE-SERVICES -n | grep <service-cluster-ip>`

**Gateway API**
- [ ] Install and configure Gateway API

**Ingress**
- [ ] Deploy two applications (app-v1, app-v2) with ClusterIP Services
- [ ] Create an Ingress routing `/v1` → app-v1, `/v2` → app-v2 on the same host
- [ ] Add a TLS section using a self-signed cert stored as a Secret
- [ ] Create a second Ingress for a different hostname and verify host-based routing
- [ ] Test: `curl -H 'Host: myapp.example.com' http://<node-ip>:<nodeport>/v1`

---

## Part A — Services, Endpoints, DNS, kube-proxy

### 0. Namespace

```bash
kubectl create namespace svc-demo
```

### 1. Inspect kube-proxy mode

```bash
kubectl get pods -n kube-system -l k8s-app=kube-proxy -o wide
kubectl logs -n kube-system <kube-proxy-pod-name> | grep 'Using'
# expect: "Using iptables Proxier"
```

Loop across every node's kube-proxy pod at once instead of picking one by
hand:

```bash
for pod in $(kubectl get pods -n kube-system -l k8s-app=kube-proxy -o name); do
  echo "== $pod =="
  kubectl logs -n kube-system "$pod" | grep 'Using'
done
```

kubeadm defaults kube-proxy to **iptables** mode unless `kubeadm init` was
given a `KubeProxyConfiguration` with `mode: ipvs` — this cluster's bootstrap
doc never does that, so every node should report `Using iptables Proxier`.
The mode is also readable straight from the config the DaemonSet mounts,
without touching any pod logs:

```bash
kubectl get configmap kube-proxy -n kube-system -o yaml | grep 'mode:'
```

### 2. Create a Service and inspect its Endpoints

```yaml
# myservice.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: myservice
  namespace: svc-demo
spec:
  replicas: 2
  selector:
    matchLabels:
      app: myservice
  template:
    metadata:
      labels:
        app: myservice
    spec:
      containers:
        - name: nginx
          image: nginx:1.25
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: myservice
  namespace: svc-demo
spec:
  selector:
    app: myservice
  ports:
    - port: 80
      targetPort: 80
```

```bash
kubectl apply -f myservice.yaml
kubectl rollout status deployment/myservice -n svc-demo
kubectl get endpoints myservice -n svc-demo
# Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice
# NAME        ENDPOINTS                     AGE
# myservice   10.244.x.x:80,10.244.y.y:80   ...
```

The deprecation warning is expected on this cluster (v1.34/v1.35) — 1.33 is
when the `v1 Endpoints` API itself got the deprecation annotation that makes
`kubectl` print that line. The object still populates and the command still
works exactly as shown; the exam objective just predates the warning. The
`Endpoints` object is kept around for compatibility, but since 1.21
kube-proxy actually watches `EndpointSlices`, which shard better at scale.
Both exist for the same Service:

```bash
kubectl get endpointslices -n svc-demo -l kubernetes.io/service-name=myservice
```

### 3. Add/remove a pod label — watch Endpoints change live

Endpoints membership is selector-driven and re-evaluated continuously, not
just at Service creation. Add a standalone pod that starts **without** the
`app: myservice` label so it's not yet a member:

```yaml
# label-demo-pod.yaml
apiVersion: v1
kind: Pod
metadata:
  name: label-demo
  namespace: svc-demo
  labels:
    role: label-demo   # deliberately NOT app: myservice yet
spec:
  containers:
    - name: nginx
      image: nginx:1.25
```

```bash
kubectl apply -f label-demo-pod.yaml
kubectl wait pod/label-demo -n svc-demo --for=condition=Ready --timeout=60s

kubectl get endpoints myservice -n svc-demo -w &
WATCH_PID=$!

kubectl label pod label-demo -n svc-demo app=myservice
sleep 3   # let the watch print the update

kubectl label pod label-demo -n svc-demo app-
sleep 3

kill $WATCH_PID
```

The `-w` stream shows a third IP appear in the `ENDPOINTS` column within a
couple seconds of the label being added, then drop back to two the moment
`app-` removes it — no restart, no re-apply, just the selector re-matching.

### 4. Headless Service for a StatefulSet — resolve individual pod DNS

```yaml
# web-statefulset.yaml
apiVersion: v1
kind: Service
metadata:
  name: web-headless
  namespace: svc-demo
spec:
  clusterIP: None
  selector:
    app: web
  ports:
    - port: 80
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: web
  namespace: svc-demo
spec:
  serviceName: web-headless
  replicas: 3
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: nginx
          image: nginx:1.25
          ports:
            - containerPort: 80
```

```bash
kubectl apply -f web-statefulset.yaml
kubectl rollout status statefulset/web -n svc-demo
kubectl get pods -n svc-demo -l app=web -o wide   # web-0, web-1, web-2
```

`clusterIP: None` is what makes it headless — instead of load-balancing to
one virtual IP, CoreDNS returns one A record per ready pod, plus a stable
per-pod DNS name derived from the StatefulSet's ordinal and the
`serviceName` it points at:

```bash
kubectl run dns-debug -n svc-demo --image=busybox:1.36 --restart=Never -- sleep 3600
kubectl wait pod/dns-debug -n svc-demo --for=condition=Ready --timeout=60s

kubectl exec -n svc-demo dns-debug -- nslookup web-headless.svc-demo.svc.cluster.local
# returns 3 A records, one per pod IP

kubectl exec -n svc-demo dns-debug -- nslookup web-0.web-headless.svc-demo.svc.cluster.local
# returns exactly web-0's IP — this per-pod name is what lets StatefulSet
# members address each other individually (e.g. for clustering/replication)
```

### 5. ExternalName Service pointing to `example.com`

```yaml
# external-example.yaml
apiVersion: v1
kind: Service
metadata:
  name: external-example
  namespace: svc-demo
spec:
  type: ExternalName
  externalName: example.com
```

```bash
kubectl apply -f external-example.yaml
kubectl get svc external-example -n svc-demo   # CLUSTER-IP is <none>
kubectl exec -n svc-demo dns-debug -- nslookup external-example.svc-demo.svc.cluster.local
# CoreDNS answers with a CNAME to example.com, then example.com's own A record
```

`ExternalName` has no ClusterIP and no Endpoints — it's a pure DNS-level
CNAME, resolved by CoreDNS and never touched by kube-proxy. That's the
detail this exercise is really testing: `kubectl get endpoints
external-example -n svc-demo` returns nothing, on purpose.

### 6. Inspect iptables rules for a Service

```bash
CLUSTER_IP=$(kubectl get svc myservice -n svc-demo -o jsonpath='{.spec.clusterIP}')
echo $CLUSTER_IP
```

SSH to any node (kube-proxy programs identical rules on all of them) —
`k8s-worker-1` here:

```bash
ssh ubuntu@10.0.31.54

sudo iptables -t nat -L KUBE-SERVICES -n | grep <CLUSTER_IP>
# KUBE-SVC-<hash>  tcp  --  0.0.0.0/0  <CLUSTER_IP>  /* svc-demo/myservice */ tcp dpt:80
```

That line is a jump to a per-Service chain — follow it to see the actual
load-balancing and DNAT:

```bash
sudo iptables -t nat -L KUBE-SVC-<hash> -n
# splits traffic ~50/50 (via -m statistic --mode random) across two
# KUBE-SEP-<hash> chains, one per endpoint

sudo iptables -t nat -L KUBE-SEP-<hash> -n
# DNAT   all  --  0.0.0.0/0  0.0.0.0/0  to:<pod-ip>:80
```

`KUBE-SERVICES` → `KUBE-SVC-*` → `KUBE-SEP-*` is the three-level chain
structure the iptables proxier builds for every Service: dispatch by
ClusterIP, then fan out by endpoint, then DNAT to the pod. This is also
exactly why step 1 matters here — an IPVS-mode cluster wouldn't have any of
these chains, and you'd need `ipvsadm -L -n` instead.

---

## Part B — Gateway API

### 7. Install and configure Gateway API

Gateway API is a set of CRDs (`Gateway`, `GatewayClass`, `HTTPRoute`, ...)
with no built-in controller — something has to implement them, the same way
`ingress-nginx` implements the older Ingress API. This cluster has no
Gateway API implementation yet, so this step installs both: the CRDs, then
[NGINX Gateway Fabric](https://github.com/nginx/nginx-gateway-fabric) as the
controller. Pin versions to whatever's current when you run this —
`v1.6.1` (Gateway API) and `v2.6.7` (NGINX Gateway Fabric) were latest as of
writing:

```bash
# 1. Gateway API CRDs (standard channel — GA resources only)
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml
kubectl get crd | grep gateway.networking.k8s.io

# 2. NGINX Gateway Fabric's own CRDs (NginxProxy, etc.), then the controller
kubectl apply --server-side -f https://raw.githubusercontent.com/nginx/nginx-gateway-fabric/v2.6.7/deploy/crds.yaml
kubectl apply -f https://raw.githubusercontent.com/nginx/nginx-gateway-fabric/v2.6.7/deploy/default/deploy.yaml

kubectl -n nginx-gateway rollout status deployment/nginx-gateway
kubectl get gatewayclass
# NAME    CONTROLLER                        ACCEPTED   AGE
# nginx   gateway.nginx.org/nginx-gateway   True       ...
```

The controller Deployment (`nginx-gateway` namespace) is the **control
plane** — it only gets a ClusterIP Service for internal use. The actual
data-plane proxy that handles real traffic is provisioned separately, per
`Gateway` object, the first time you create one:

```yaml
# demo-gateway.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: demo-gateway
  namespace: gateway-demo
spec:
  gatewayClassName: nginx
  listeners:
    - name: http
      port: 80
      protocol: HTTP
```

```bash
kubectl create namespace gateway-demo
kubectl apply -f demo-gateway.yaml
kubectl get gateway demo-gateway -n gateway-demo   # PROGRAMMED -> True once ready
kubectl get svc -n gateway-demo                    # demo-gateway-nginx, type LoadBalancer by default
```

This cluster has no cloud load balancer, so switch that Service to
`NodePort` via the `NginxProxy` resource NGF auto-creates alongside the
controller:

```bash
kubectl edit nginxproxy -n nginx-gateway ngf-proxy-config
```

Add under `spec`:

```yaml
spec:
  kubernetes:
    service:
      type: NodePort
```

```bash
kubectl get svc demo-gateway-nginx -n gateway-demo   # now NodePort
```

Wire up a tiny app and an `HTTPRoute` to prove traffic actually flows
through it:

```yaml
# gw-demo-app.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gw-demo-app
  namespace: gateway-demo
spec:
  replicas: 1
  selector:
    matchLabels:
      app: gw-demo-app
  template:
    metadata:
      labels:
        app: gw-demo-app
    spec:
      containers:
        - name: nginx
          image: nginx:1.25
          command: ["sh", "-c", "echo '<h1>gateway api demo</h1>' > /usr/share/nginx/html/index.html && nginx -g 'daemon off;'"]
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: gw-demo-app
  namespace: gateway-demo
spec:
  selector:
    app: gw-demo-app
  ports:
    - port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: gw-demo-route
  namespace: gateway-demo
spec:
  parentRefs:
    - name: demo-gateway
  rules:
    - backendRefs:
        - name: gw-demo-app
          port: 80
```

```bash
kubectl apply -f gw-demo-app.yaml
kubectl rollout status deployment/gw-demo-app -n gateway-demo

NODE_PORT=$(kubectl get svc demo-gateway-nginx -n gateway-demo -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')
curl http://10.0.31.54:$NODE_PORT/
# <h1>gateway api demo</h1>
```

---

## Part C — Ingress: path routing, TLS, host routing

### 8. Deploy app-v1, app-v2 with ClusterIP Services

```bash
kubectl create namespace ingress-demo
```

```yaml
# app-v1.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-v1
  namespace: ingress-demo
spec:
  replicas: 2
  selector:
    matchLabels:
      app: app-v1
  template:
    metadata:
      labels:
        app: app-v1
    spec:
      containers:
        - name: nginx
          image: nginx:1.25
          command: ["sh", "-c", "echo '<h1>app-v1</h1>' > /usr/share/nginx/html/index.html && nginx -g 'daemon off;'"]
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: app-v1
  namespace: ingress-demo
spec:
  selector:
    app: app-v1
  ports:
    - port: 80
```

```yaml
# app-v2.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-v2
  namespace: ingress-demo
spec:
  replicas: 2
  selector:
    matchLabels:
      app: app-v2
  template:
    metadata:
      labels:
        app: app-v2
    spec:
      containers:
        - name: nginx
          image: nginx:1.25
          command: ["sh", "-c", "echo '<h1>app-v2</h1>' > /usr/share/nginx/html/index.html && nginx -g 'daemon off;'"]
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: app-v2
  namespace: ingress-demo
spec:
  selector:
    app: app-v2
  ports:
    - port: 80
```

```bash
kubectl apply -f app-v1.yaml -f app-v2.yaml
kubectl rollout status deployment/app-v1 -n ingress-demo
kubectl rollout status deployment/app-v2 -n ingress-demo
```

Ingress needs a controller to actually act on `Ingress` objects — install
`ingress-nginx` as a `NodePort` (no MetalLB in this cluster, so a
`LoadBalancer`-type Service would stay `<pending>` forever). Skip this if
you already installed it while working through
[cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md) —
`kubectl apply` is idempotent, so re-running it is harmless either way:

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/baremetal/deploy.yaml
kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller
```

### 9. Ingress routing `/v1` → app-v1, `/v2` → app-v2 on the same host

`ingress-nginx` matches `/v1` as a literal path prefix and forwards the
whole thing (`/v1/...`) upstream — but neither app's nginx knows anything
about a `/v1` prefix, it only serves `/`. The `rewrite-target` +
`use-regex` annotation pair strips the prefix before proxying:

```yaml
# path-routing-demo.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: path-routing-demo
  namespace: ingress-demo
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/rewrite-target: /$2
spec:
  ingressClassName: nginx
  rules:
    - host: netapp.example.com
      http:
        paths:
          - path: /v1(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: app-v1
                port:
                  number: 80
          - path: /v2(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: app-v2
                port:
                  number: 80
```

```bash
kubectl apply -f path-routing-demo.yaml

NODE_IP=10.0.31.54   # k8s-worker-1
HTTP_NODEPORT=$(kubectl get svc ingress-nginx-controller -n ingress-nginx -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')

curl -H 'Host: netapp.example.com' http://$NODE_IP:$HTTP_NODEPORT/v1
# <h1>app-v1</h1>
curl -H 'Host: netapp.example.com' http://$NODE_IP:$HTTP_NODEPORT/v2
# <h1>app-v2</h1>
```

`netapp.example.com` is never actually resolved via DNS anywhere here — the
`Host` header is all `ingress-nginx` uses to pick a rule, which is why
`curl -H`, not a real domain, is how this gets tested end-to-end.

### 10. TLS via a self-signed cert stored as a Secret

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout netapp-tls.key -out netapp-tls.crt \
  -subj "/CN=netapp.example.com" \
  -addext "subjectAltName=DNS:netapp.example.com"

kubectl create secret tls netapp-tls -n ingress-demo \
  --cert=netapp-tls.crt --key=netapp-tls.key
```

```yaml
# path-routing-demo.yaml (add spec.tls)
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: path-routing-demo
  namespace: ingress-demo
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/rewrite-target: /$2
spec:
  ingressClassName: nginx
  tls:
    - hosts:
        - netapp.example.com
      secretName: netapp-tls
  rules:
    - host: netapp.example.com
      http:
        paths:
          - path: /v1(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: app-v1
                port:
                  number: 80
          - path: /v2(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: app-v2
                port:
                  number: 80
```

```bash
kubectl apply -f path-routing-demo.yaml

HTTPS_NODEPORT=$(kubectl get svc ingress-nginx-controller -n ingress-nginx -o jsonpath='{.spec.ports[?(@.port==443)].nodePort}')

curl -k -H 'Host: netapp.example.com' https://$NODE_IP:$HTTPS_NODEPORT/v1
# -k because the cert is self-signed and unknown to curl's trust store

# confirm ingress-nginx is actually serving *this* cert via SNI, not its
# default fake certificate:
openssl s_client -connect $NODE_IP:$HTTPS_NODEPORT -servername netapp.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject
# subject=CN = netapp.example.com
```

### 11. Second Ingress, different hostname — verify host-based routing

Route a second, unrelated hostname to `app-v1` at `/`, on the exact same
`NodePort` as the first Ingress — proving the split happens on the `Host`
header alone, not the port or path:

```yaml
# host-routing-demo.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: host-routing-demo
  namespace: ingress-demo
spec:
  ingressClassName: nginx
  rules:
    - host: other.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: app-v1
                port:
                  number: 80
```

```bash
kubectl apply -f host-routing-demo.yaml

curl -H 'Host: other.example.com' http://$NODE_IP:$HTTP_NODEPORT/
# <h1>app-v1</h1> — same node, same port, different Host header

curl -i -H 'Host: netapp.example.com' http://$NODE_IP:$HTTP_NODEPORT/
# 404 — netapp.example.com only has /v1 and /v2 rules, no "/", which
# confirms the two hostnames really are routed independently
```

### 12. Final verification

```bash
curl -H 'Host: myapp.example.com' http://<node-ip>:<nodeport>/v1
```

Using this guide's actual names, that's:

```bash
curl -H 'Host: netapp.example.com' http://10.0.31.54:$HTTP_NODEPORT/v1
# <h1>app-v1</h1>
```

---

## Cleanup

```bash
kubectl delete namespace svc-demo
kubectl delete namespace gateway-demo
kubectl delete namespace ingress-demo

# optional — only if you don't want these running permanently
kubectl delete secret netapp-tls -n ingress-demo --ignore-not-found
kubectl delete -f https://raw.githubusercontent.com/nginx/nginx-gateway-fabric/v2.6.7/deploy/default/deploy.yaml
kubectl delete -f https://raw.githubusercontent.com/nginx/nginx-gateway-fabric/v2.6.7/deploy/crds.yaml
kubectl delete -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml
kubectl delete -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/baremetal/deploy.yaml
```

Leave `ingress-nginx` in place if
[cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md) still
depends on it.

## Troubleshooting notes specific to this environment

- **`kubectl get endpoints` prints `Warning: v1 Endpoints is deprecated in
  v1.33+; use discovery.k8s.io/v1 EndpointSlice`:** expected on this
  cluster's v1.34/v1.35 — it's a deprecation notice on the API itself, not
  an error. The command still returns correct data; `EndpointSlice` is the
  forward-looking replacement, not a required substitute yet.
- **`kubectl get endpoints` shows nothing for a brand-new Service:** the
  Service's `selector` has to exactly match the backing pods' labels, and
  the pods have to be `Ready` — an unready pod's IP is deliberately excluded
  from Endpoints (and shown separately if you check EndpointSlices'
  `NotReadyAddresses`).
- **Step 3's watch prints nothing:** the pod has to reach `Ready` before it
  can appear in Endpoints at all, hence the explicit `kubectl wait
  --for=condition=Ready` before starting the `-w` stream — a label change on
  a not-yet-ready pod does nothing visible.
- **`nslookup web-0.web-headless....` fails with `NXDOMAIN`:** almost always
  means the StatefulSet's `spec.serviceName` doesn't match the headless
  Service's actual name, or the headless Service's `selector` doesn't match
  the StatefulSet's pod labels — CoreDNS builds these per-pod records from
  the StatefulSet's own status, not the Service object alone.
- **Step 6's `grep <CLUSTER_IP>` returns nothing:** confirm you're grepping
  for the Service's ClusterIP, not a NodePort or pod IP — `KUBE-SERVICES`
  dispatches on ClusterIP (and NodePort, in a separate `KUBE-NODEPORTS`
  chain, if the Service has one). Also confirm kube-proxy is actually in
  iptables mode (step 1) — none of these chains exist under IPVS.
- **`sudo iptables ...` on the node shows different/empty output than
  expected:** Ubuntu 24.04 defaults the `iptables` command to the `nft`
  backend; kube-proxy programs rules through the same backend by default,
  so this is normally consistent, but if you've installed anything that
  touches `update-alternatives --config iptables`, try
  `sudo iptables-legacy -t nat -L KUBE-SERVICES -n` as a fallback.
- **NGF's `Gateway` stays `PROGRAMMED: Unknown` / no
  `demo-gateway-nginx` Service appears:** the control-plane Deployment
  (`nginx-gateway` namespace) has to be `Running` *and* the webhook it
  installs has to be ready before it'll reconcile a `Gateway` — recheck
  `kubectl -n nginx-gateway rollout status deployment/nginx-gateway` and
  give it another 10–20s if the Deployment just became ready.
- **Editing `nginxproxy/ngf-proxy-config` doesn't change the Service
  type:** this resource has to exist *before* the `Gateway` reconciles for
  the first time in some NGF versions — if `demo-gateway-nginx` was already
  created as `LoadBalancer`, delete and re-apply `demo-gateway.yaml` after
  the `NginxProxy` edit rather than waiting for it to update in place.
- **`/v1` and `/v2` return raw 404s or 500s from nginx instead of the
  expected page:** almost always a missing or wrong `rewrite-target` —
  without `use-regex: "true"` plus the `(/|$)(.*)` capture-group path
  syntax, `ingress-nginx` forwards the literal `/v1/...` upstream, and
  neither app's nginx has anything mounted at that path.
- **`curl -k` succeeds on step 10 but the cert subject check comes back
  empty:** `ingress-nginx` picks a cert by SNI, so `-servername
  netapp.example.com` on the `openssl s_client` call is required — without
  it you get the controller's own default self-signed "Kubernetes Ingress
  Controller Fake Certificate" instead of the one from the Secret.
- **Step 11's `other.example.com` request 404s too:** check
  `host-routing-demo`'s Ingress actually applied
  (`kubectl get ingress -n ingress-demo`) and that you're hitting the HTTP
  NodePort, not the HTTPS one — this Ingress has no `tls:` section, so only
  plain HTTP is configured for that host.
