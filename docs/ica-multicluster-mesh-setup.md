# ICA Runbook: Multi-Primary, Multi-Network Istio Mesh Across Two Clusters

Joins cluster 1 (VLAN 31) and cluster 2 (VLAN 40, from
[cka-cluster2-bootstrap.md](cka-cluster2-bootstrap.md)) into a single Istio
mesh: **multi-primary** (each cluster runs its own `istiod`, both trust each
other via a shared root CA) on **multi-network** topology (the two clusters
aren't flat-routed at the pod level, so cross-cluster traffic goes through
an east-west gateway on port 15443 instead of directly pod-to-pod). This is
the model the [official Istio multicluster
guide](https://istio.io/latest/docs/setup/install/multicluster/multi-primary_multi-network/)
calls "Multi-Primary on different networks" — check that page for the
current exact command syntax before running each step below, the same way
this repo's other Istio doc pins a minor version and warns flags drift
between releases.

**This replaces cluster 1's existing single-cluster Istio install.** The
`demo` profile install from
[ica-install-bookinfo.md](ica-install-bookinfo.md) has no shared root CA and
no network/mesh identity, so it can't join a multi-cluster mesh as-is —
step 4 below uninstalls and reinstalls it with the settings this doc needs.
Bookinfo, VirtualServices, etc. from the earlier ICA docs get removed by
that uninstall too; redeploy what you want to keep afterward.

## 0. Prerequisites

- Both clusters bootstrapped and `Ready`:
  [cka-cluster-bootstrap.md](cka-cluster-bootstrap.md) (cluster 1) and
  [cka-cluster2-bootstrap.md](cka-cluster2-bootstrap.md) (cluster 2)
- A single `~/.kube/config` with both clusters as separate contexts named
  `cluster1` and `cluster2` (step 6 of the cluster 2 doc walks through the
  merge) — every command below assumes those two context names
- `istioctl` 1.29.6 on your `PATH`, same download as
  `ica-install-bookinfo.md` step 1
- Routing between VLAN 31 and VLAN 40 already works at the network layer
  (confirmed prerequisite for this doc, not something Terraform/Kubernetes
  sets up) — both directions matter: cluster 1's `istiod` needs to reach
  cluster 2's API server (`10.0.40.51:6443`) and vice versa for the remote
  secrets in step 8, independently of the east-west gateway data path

```bash
export CTX1=cluster1
export CTX2=cluster2
cd istio-1.29.6   # wherever step 1 of ica-install-bookinfo.md unpacked it
```

## 1. Uninstall cluster 1's existing single-cluster Istio

```bash
istioctl uninstall --context=$CTX1 --purge -y
kubectl --context=$CTX1 delete namespace istio-system
```

Same commands as step 8 of `ica-install-bookinfo.md` — repeated here because
this doc's install (step 4) needs a clean `istio-system` namespace with no
leftover CRDs from the single-cluster profile.

## 2. Generate a shared root CA and per-cluster intermediate certs

Multi-primary trust depends on both clusters' `istiod` presenting
certificates signed by the *same* root — this is what lets a workload in
cluster 1 verify mTLS from a workload in cluster 2. Istio ships a sample
Makefile that generates a self-signed root plus one intermediate CA per
cluster:

```bash
mkdir -p ../certs && cd ../certs

make -f ../istio-1.29.6/tools/certs/Makefile.selfsigned.mk root-ca
make -f ../istio-1.29.6/tools/certs/Makefile.selfsigned.mk cluster1-cacerts
make -f ../istio-1.29.6/tools/certs/Makefile.selfsigned.mk cluster2-cacerts
```

This produces `cluster1/` and `cluster2/` directories, each with a
`ca-cert.pem`, `ca-key.pem`, `root-cert.pem`, and `cert-chain.pem` derived
from the same `root-cert.pem`. Self-signed is fine for a homelab; a real
deployment would chain to an existing internal CA instead.

Load each cluster's intermediate CA into a `cacerts` Secret in
`istio-system` — this has to exist *before* `istioctl install` in step 4,
otherwise Istio generates its own unrelated self-signed CA per cluster and
the two control planes won't trust each other:

```bash
kubectl --context=$CTX1 create namespace istio-system
kubectl --context=$CTX1 create secret generic cacerts -n istio-system \
  --from-file=cluster1/ca-cert.pem \
  --from-file=cluster1/ca-key.pem \
  --from-file=cluster1/root-cert.pem \
  --from-file=cluster1/cert-chain.pem

kubectl --context=$CTX2 create namespace istio-system
kubectl --context=$CTX2 create secret generic cacerts -n istio-system \
  --from-file=cluster2/ca-cert.pem \
  --from-file=cluster2/ca-key.pem \
  --from-file=cluster2/root-cert.pem \
  --from-file=cluster2/cert-chain.pem

cd ../istio-1.29.6
```

## 3. Label each cluster's network

```bash
kubectl --context=$CTX1 label namespace istio-system topology.istio.io/network=network1
kubectl --context=$CTX2 label namespace istio-system topology.istio.io/network=network2
```

This is what tells each cluster's east-west gateway (step 5) which network
it belongs to — it has to be in place before that gateway is deployed.

## 4. Install Istio on both clusters

```bash
cat <<EOF > /tmp/cluster1.yaml
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
metadata:
  name: cluster1
spec:
  profile: demo
  values:
    global:
      meshID: mesh1
      multiCluster:
        clusterName: cluster1
      network: network1
EOF
istioctl install --context=$CTX1 -f /tmp/cluster1.yaml -y

cat <<EOF > /tmp/cluster2.yaml
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
metadata:
  name: cluster2
spec:
  profile: demo
  values:
    global:
      meshID: mesh1
      multiCluster:
        clusterName: cluster2
      network: network2
EOF
istioctl install --context=$CTX2 -f /tmp/cluster2.yaml -y
```

Same `demo` profile as the single-cluster install, plus the three
multi-cluster fields: `meshID` ties both clusters into one logical mesh,
`clusterName` gives each a unique identity other clusters reference it by,
and `network` matches the namespace label from step 3.

## 5. Deploy the east-west gateway on both clusters

```bash
samples/multicluster/gen-eastwest-gateway.sh --mesh mesh1 --cluster cluster1 --network network1 | \
  istioctl --context=$CTX1 install -y -f -

samples/multicluster/gen-eastwest-gateway.sh --mesh mesh1 --cluster cluster2 --network network2 | \
  istioctl --context=$CTX2 install -y -f -
```

This gateway is what actually carries cross-cluster traffic: it terminates
on port 15443 and uses the SNI in the (still mTLS-encrypted) ClientHello to
route to the right service, without ever decrypting the payload itself —
that's what lets it live outside each workload's own mTLS trust boundary
while still only forwarding traffic the mesh's mTLS already authenticated.

```bash
kubectl --context=$CTX1 -n istio-system get svc istio-eastwestgateway
kubectl --context=$CTX2 -n istio-system get svc istio-eastwestgateway
```

Cluster 1 has `kube-vip-cloud-provider` configured (`cka-cluster-bootstrap.md`
step 13, range `10.0.31.60-70`), so its gateway should get a real
`EXTERNAL-IP`. Cluster 2 has no LoadBalancer IPAM, so `EXTERNAL-IP` stays
`<pending>` — a `LoadBalancer` Service still gets a `NodePort` by default, so
any cluster 2 node IP on that `NodePort` is reachable for manual `curl`/`ssh`
purposes, **but istiod's own automatic cross-network gateway discovery does
not fall back to it** (see step 6 below) — find the NodePort anyway, the next
step needs it:

```bash
kubectl --context=$CTX2 -n istio-system get svc istio-eastwestgateway \
  -o jsonpath='{.spec.ports[?(@.port==15443)].nodePort}'
```

## 6. Manually register the network gateway for any cluster without LB IPAM

Istio's automatic cross-network gateway discovery (what lets `istiod` rewrite
a remote pod's IP to "go through the gateway instead") only works off a
`LoadBalancer` Service's `.status.loadBalancer.ingress` — it does **not**
fall back to a `NodePort`, even though the NodePort is perfectly reachable.
Confirm this is actually the gap before assuming it's something else:

```bash
kubectl --context=$CTX1 -n istio-system exec deploy/istiod -- \
  curl -s localhost:8080/debug/networkz
# only network1 listed, network2 missing == this is the problem
```

Without a registered gateway for a network, `istiod` doesn't error — it
silently falls back to handing out the endpoint's raw pod IP, which is
unroutable from the other cluster's network. Symptom in Envoy: the endpoint
shows `HEALTHY` in `istioctl proxy-config endpoints` but its `cx_connect_fail`
stat climbs on every real request, and the client (e.g. a browser hitting
Bookinfo) sees a hang followed by a timeout/disconnect rather than a fast,
obvious error.

The fix is `values.global.meshNetworks` — an explicit address+port override
that bypasses the LB-status requirement entirely, added to the *consuming*
cluster's IstioOperator config (cluster 1, since that's where the client
proxy lives that needs to resolve cluster 2's gateway):

```bash
export NODEPORT=$(kubectl --context=$CTX2 -n istio-system get svc istio-eastwestgateway \
  -o jsonpath='{.spec.ports[?(@.port==15443)].nodePort}')
export CLUSTER2_NODE_IP=10.0.40.51   # any cluster 2 node IP works, NodePort is cluster-wide

cat <<EOF > /tmp/cluster1.yaml
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
metadata:
  name: cluster1
spec:
  profile: demo
  values:
    global:
      meshID: mesh1
      multiCluster:
        clusterName: cluster1
      network: network1
      meshNetworks:
        network2:
          endpoints:
          - fromRegistry: cluster2
          gateways:
          - address: ${CLUSTER2_NODE_IP}
            port: ${NODEPORT}
EOF
istioctl install --context=$CTX1 -f /tmp/cluster1.yaml -y
```

This is additive to the `cluster1.yaml` from step 4 — reapplying via
`istioctl install` is idempotent and just updates the `istio-system/istio`
ConfigMap's `meshNetworks` key and rolls `istiod`, it doesn't touch anything
else. Only cluster 1 needs this: cluster 2's own gateway discovery of
cluster 1's network already works automatically, since cluster 1's gateway
*does* have a real LB IP. If a future cluster in this mesh also lacks LB
IPAM, give whichever cluster(s) need to reach it the same treatment.

Verify the gateway is now registered:

```bash
kubectl --context=$CTX1 -n istio-system exec deploy/istiod -- curl -s localhost:8080/debug/networkz
# both network1 and network2 should be listed now
```

## 7. Expose services through the gateway

```bash
kubectl --context=$CTX1 apply -n istio-system -f samples/multicluster/expose-services.yaml
kubectl --context=$CTX2 apply -n istio-system -f samples/multicluster/expose-services.yaml
```

Without this, the east-west gateway is up but not configured to forward
anything — this Gateway resource is what tells it to accept traffic for any
`*.local` service and hand it to the right sidecar.

## 8. Exchange remote secrets

Each cluster's `istiod` needs direct read access to the *other* cluster's
Kubernetes API (not through the east-west gateway — that path is
control-plane, not data-plane) so it can discover the other cluster's
Service/Endpoint objects and include them in its own xDS config:

```bash
istioctl create-remote-secret --context=$CTX1 --name=cluster1 | \
  kubectl apply -f - --context=$CTX2

istioctl create-remote-secret --context=$CTX2 --name=cluster2 | \
  kubectl apply -f - --context=$CTX1
```

Verify both sides see each other:

```bash
istioctl remote-clusters --context=$CTX1
istioctl remote-clusters --context=$CTX2
# expect both cluster1 and cluster2 listed, SYNCED
```

## 9. Verify with a cross-cluster Bookinfo split

Deploy Bookinfo with `reviews-v3` on cluster 2 and everything else
(`productpage`, `details`, `ratings`, `reviews-v1`/`v2`) on cluster 1, then
confirm `productpage` load-balances across both clusters:

```bash
kubectl --context=$CTX1 label namespace default istio-injection=enabled
kubectl --context=$CTX2 label namespace default istio-injection=enabled

kubectl --context=$CTX1 apply -f samples/bookinfo/platform/kube/bookinfo.yaml -l 'app,version notin (v3)'
kubectl --context=$CTX2 apply -f samples/bookinfo/platform/kube/bookinfo.yaml -l 'app=reviews,version=v3'
kubectl --context=$CTX2 apply -f samples/bookinfo/platform/kube/bookinfo.yaml -l 'account=reviews'
kubectl --context=$CTX2 apply -f samples/bookinfo/platform/kube/bookinfo.yaml -l 'service=reviews'
kubectl --context=$CTX2 apply -f samples/bookinfo/platform/kube/bookinfo.yaml -l 'service=ratings'
```

Cluster 2 needs the `reviews` **Service** object too, not just the
`reviews-v3` Deployment and its ServiceAccount — Istio matches cross-cluster
endpoints for the same hostname (`reviews.default.svc.cluster.local`), which
means both clusters need a local `reviews` Service for their own Kubernetes
to attach endpoints to before `istiod` merges the two lists. Re-check the
label selectors against `bookinfo.yaml` in your unpacked download if any of
these `apply -l` calls apply zero objects — the labels above match Istio's
own multicluster verification example but exact label names have shifted
across sample revisions.

The `ratings` Service (last line above) is the same rule applied in the
*other* direction, one hop further into the call graph: `reviews-v3` itself
calls `ratings` to fetch star counts, and `ratings`'s actual pod only runs on
cluster 1. Without a `ratings` Service object on cluster 2 too, `reviews-v3`'s
own container can't even resolve the hostname — it fails with
`UnknownHostException` at the DNS layer, before Envoy or the mesh get
involved at all, and productpage renders "Ratings service is currently
unavailable" instead of stars for that review. No `ratings` *Deployment* goes
on cluster 2 — only the Service front, so cluster 2's own CoreDNS has
something to resolve `ratings.default.svc.cluster.local` to, and `istiod`
merges in cluster 1's real endpoint the same way it does for `reviews`. This
generalizes: **every Service a cross-cluster workload calls, transitively,
needs a local Service object in that workload's own cluster** — it's not
enough for the Service to exist wherever its pods happen to run.

Confirm cross-cluster load balancing:

```bash
kubectl --context=$CTX1 exec "$(kubectl --context=$CTX1 get pod -l app=productpage -o jsonpath='{.items[0].metadata.name}')" \
  -c istio-proxy -- sh -c 'for i in $(seq 1 20); do curl -s localhost:9080/productpage | grep -o "reviews-v[0-9]*" ; done' \
  2>/dev/null || echo "adjust the grep — bookinfo's HTML doesn't literally print the pod version, use istioctl proxy-config instead:"

istioctl proxy-config endpoints --context=$CTX1 \
  "$(kubectl --context=$CTX1 get pod -l app=productpage -o jsonpath='{.items[0].metadata.name}')" \
  --cluster "outbound|9080||reviews.default.svc.cluster.local"
```

The endpoints list should show the cluster 2 endpoint as step 6's gateway
address (`10.0.40.51:32008` in this setup), not a raw `10.244.x.x` pod IP —
if it's still a raw pod IP, step 6 wasn't applied yet or didn't take, and
the endpoint will show `HEALTHY` while quietly failing every real
connection (`cx_connect_fail` climbing in the same `istioctl proxy-config
endpoints` output confirms this — an endpoint can report healthy and still
be completely unreachable, since EDS health and actual TCP reachability are
different things here). A `HEALTHY`-looking gateway-address endpoint is
necessary but not sufficient proof the mesh actually works end to end —
confirm it for real by loading Bookinfo in a browser (or looping `curl` at
its ingress IP, `cka-cluster-bootstrap.md`'s VIP-equivalent for cluster 1)
enough times to cycle through all three `reviews` versions with no "Error
fetching product reviews" — that's the only test that catches a
still-broken data path a clean-looking endpoint list can hide.

Getting `reviews-v3` itself reachable isn't the finish line, either — once a
request lands on `reviews-v3` specifically, confirm it *also* shows actual
star ratings (an `svg`/`glyphicon-star` element per review) rather than "the
page loaded, no top-level error" being mistaken for success:

```bash
for i in $(seq 1 15); do
  OUT=$(curl -sk http://<cluster-1-ingress-ip>/productpage)
  echo "$OUT" | grep -q "reviews-v3" && { echo "$OUT" | grep -c "glyphicon-star"; break; }
done
# a nonzero count means stars rendered; "Ratings service is currently
# unavailable" in $OUT instead means the ratings Service step above is
# missing or didn't take
```

---

## Troubleshooting notes specific to this environment

- **`istioctl remote-clusters` shows a cluster as unreachable, not
  `SYNCED`:** almost always the cross-VLAN routing prerequisite from step 0
  — confirm from a cluster 1 node that `curl -k https://10.0.40.51:6443/livez`
  succeeds, and the reverse from a cluster 2 node against `10.0.31.59:6443`
  (cluster 1's VIP).
- **East-west gateway `Service` has no endpoints:** check
  `kubectl -n istio-system get pods -l istio=eastwestgateway` came up
  `Running` on the cluster in question — a `Pending` gateway pod is usually
  the same resource-fit issue `ica-install-bookinfo.md` flags for the demo
  profile in general.
- **Cross-cluster endpoints never appear in `istioctl proxy-config
  endpoints`:** re-check step 7 (`expose-services.yaml`) was applied to
  *both* clusters and step 8's remote secrets were applied to the *other*
  cluster's context, not re-applied to their own (easy to transpose — the
  secret generated `--context=$CTX1` is meant for `$CTX2`, not itself).
- **Endpoint appears, shows `HEALTHY`, but every real request through it
  hangs and times out (`cx_connect_fail` rising in `istioctl proxy-config
  endpoints`), and it's a raw pod IP instead of a gateway address:** this is
  step 6's gap — the consuming cluster's `istiod` never learned a gateway
  address for the other network (check with `kubectl -n istio-system exec
  deploy/istiod -- curl -s localhost:8080/debug/networkz`; a missing network
  in that list is the tell) — almost always because that network's east-west
  gateway `Service` has no LB IPAM and thus no `.status.loadBalancer.ingress`
  for Istio's automatic discovery to pick up. Add the `meshNetworks` override
  from step 6 rather than assuming the remote secrets or expose-services step
  is broken — those were both fine in the case that motivated this note.
- **`reviews-v3` loads and looks fine at the top level, but shows "Ratings
  service is currently unavailable" instead of stars:** this is one layer
  deeper than the previous note — `reviews-v3` itself is reachable, but
  *its* call to `ratings` is failing. Check
  `kubectl --context=$CTX2 logs deployment/reviews-v3 -c reviews` for
  `UnknownHostException: ratings` — that's a DNS failure inside cluster 2,
  before Envoy is even involved (confirm with
  `kubectl --context=$CTX2 logs deployment/reviews-v3 -c istio-proxy`, which
  will show *no* outbound log lines for `ratings` at all if this is the
  cause). Fixed by the `service=ratings` line in step 9 — cluster 2 needs a
  local `ratings` Service object even though it never runs the `ratings`
  pod itself.
- **`reviews-v3` Service/Deployment split from step 9 doesn't behave as
  expected:** this is the part of this doc most likely to have drifted from
  upstream — diff your unpacked `samples/bookinfo/platform/kube/bookinfo.yaml`
  against the label selectors used above before assuming the mesh config is
  broken.
