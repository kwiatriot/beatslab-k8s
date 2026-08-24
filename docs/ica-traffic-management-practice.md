# ICA Runbook: Traffic Management — VirtualService, DestinationRule, Canary, Fault Injection

Runbook for the "Traffic Management" corner of the ICA syllabus — routing,
weighted rollouts, fault injection, timeouts/retries, and circuit breaking,
all built on the Bookinfo app deployed in
[ica-install-bookinfo.md](ica-install-bookinfo.md). That doc proved east-west
traffic works over the mesh; this one exercises the actual `VirtualService`
and `DestinationRule` primitives the exam tests, plus exposes Bookinfo
through the Istio ingress gateway so requests can be driven from outside the
cluster instead of from `kubectl exec`.

Everything here runs from your workstation kubeconfig — no SSH into any
node required, except to pick a node IP to curl against (there's no cloud
load balancer in this homelab, same constraint as the Ingress/Gateway API
work in [cka-services-networking-practice.md](cka-services-networking-practice.md)).

## Prerequisites

- Bookinfo deployed with sidecars injected — steps 1–7 of
  [ica-install-bookinfo.md](ica-install-bookinfo.md), all pods `2/2 Running`
  in the `default` namespace
- `istioctl` still on `PATH` (or the `istio-1.29.6/` download directory
  handy) — the YAML files this doc applies ship under
  `samples/bookinfo/networking/` in that same download

```bash
kubectl get pods   # sanity check — expect 2/2 on details, productpage, ratings, reviews-v1/v2/v3
```

## Checklist

- [ ] Expose Bookinfo through the Istio ingress gateway (`Gateway` + `VirtualService`)
- [ ] Apply `DestinationRule` subsets and pin all traffic to `reviews` v1
- [ ] Route based on request header (end-user identity) to a specific subset
- [ ] Shift traffic by weight — 50/50 canary, then 100% to the new version
- [ ] Inject a fault (delay, then abort) scoped to one user
- [ ] Override the default timeout on a route, and add a retry policy
- [ ] (Bonus) Trip a circuit breaker with `DestinationRule` connection-pool limits

---

## Part A — Expose Bookinfo through the ingress gateway

### 1. Apply the Bookinfo Gateway and VirtualService

```bash
kubectl apply -f samples/bookinfo/networking/bookinfo-gateway.yaml
kubectl get gateway,virtualservice
```

`bookinfo-gateway.yaml` defines a `Gateway` binding to the `istio` ingress
gateway's `istio: ingressgateway` selector on port 80 for host `*`, plus a
`VirtualService` routing `/productpage`, `/static`, `/login`, `/logout`, and
`/api/v1/products*` to the `productpage` Service. Until this applies, the
ingress gateway pod is up but has nothing telling it what to do with
inbound traffic — it'd 404 everything.

### 2. Find the ingress gateway's reachable address

The `demo` profile creates `istio-ingressgateway` as `type: LoadBalancer` —
this bare-metal cluster has no cloud controller to satisfy that, so
`EXTERNAL-IP` stays `<pending>` forever. It still gets `NodePort`s allocated
underneath (LoadBalancer-type Services keep them unless
`allocateLoadBalancerNodePorts: false` is set), so use those directly, the
same pattern as `ingress-nginx` and NGINX Gateway Fabric in the CKA
networking doc:

```bash
kubectl get svc istio-ingressgateway -n istio-system

INGRESS_HOST=10.0.31.54   # k8s-worker-1 — any node works, kube-proxy routes it
INGRESS_PORT=$(kubectl -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.spec.ports[?(@.name=="http2")].nodePort}')
echo "$INGRESS_HOST:$INGRESS_PORT"
```

### 3. Confirm productpage is reachable through the gateway

```bash
curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -o "<title>.*</title>"
# <title>Simple Bookstore App</title>
```

This is the meaningful difference from step 7 of the install doc: that curl
went pod-to-Service straight through the mesh; this one enters through the
`istio-ingressgateway` Envoy first, which is what makes it north-south
traffic and what the rest of this doc's routing rules actually govern.

---

## Part B — DestinationRule subsets, default routing to v1

### 4. Define subsets for every Bookinfo service

```bash
kubectl apply -f samples/bookinfo/networking/destination-rule-all.yaml
kubectl get destinationrules -o yaml
```

Each `reviews`/`ratings`/`details`/`productpage` `DestinationRule` declares
named `subsets` (`v1`, `v2`, `v3` for `reviews`; just `v1` for the others)
keyed off the `version` pod label already set in `bookinfo.yaml`. A
`DestinationRule` on its own **routes nothing** — it just gives
`VirtualService` rules a name (`subset: v2`) to point at instead of raw pod
labels. This file ships in a plain-text and an `-mtls` variant
(`destination-rule-all-mtls.yaml`); this doc uses the plain one since
`PeerAuthentication`/mTLS is the next runbook's topic, not this one's.

### 5. Pin all traffic to reviews v1

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-all-v1.yaml
```

```bash
for i in $(seq 1 5); do
  curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -c "glyphicon-star"
done
# 0, every time
```

`reviews-v1` never calls the `ratings` service at all, so no star rating
ever renders — the `0` count is the tell that every request landed on `v1`,
regardless of how many times you refresh. This is the baseline every later
part resets back to.

---

## Part C — Route by request header (end-user identity)

### 6. Route "jason" to v2, everyone else stays on v1

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-reviews-test-v2.yaml
kubectl get virtualservice reviews -o yaml
```

The rule matches on an `end-user: jason` HTTP header. `productpage`'s own
code sets that header on its downstream call to `reviews` whenever the
request carries a `user=jason` session cookie — the normal path is signing
in through the web UI, but since this doc stays curl-only, set the cookie
directly:

```bash
curl -s -b "user=jason" "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -c "glyphicon-star"
# > 0 — jason lands on v2 (black stars)

curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -c "glyphicon-star"
# 0 — no cookie, no end-user header, still matches the v1 default
```

This is the exam-relevant point: the routing decision is made entirely on
an HTTP header Envoy can see, not on any session state Istio itself tracks.

---

## Part D — Weighted traffic shifting (canary)

### 7. 50/50 canary between v1 and v3

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-reviews-50-v3.yaml
```

```bash
for i in $(seq 1 20); do
  curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -q "color: red" && echo v3 || echo v1
done | sort | uniq -c
#   ~10 v1
#   ~10 v3
```

`v3`'s reviews render star ratings in red (`style="color: red"` in the
markup) — that's what makes the two subsets distinguishable from plain
`curl` output without parsing HTML. The split is approximate, not exact
50/50 over only 20 samples; Envoy's weighted routing is probabilistic per
request, not a strict round-robin.

### 8. Complete the rollout — 100% to v3

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-reviews-v3.yaml
```

```bash
for i in $(seq 1 5); do
  curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -q "color: red" && echo v3 || echo v1
done
# v3, every time
```

Same mechanism as the 50/50 step, just one `weight: 100` route instead of
two — this is the "finish the canary" half of the same primitive, not a
different feature.

---

## Part E — Fault injection

### 9. Inject a 7s delay for jason only

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-ratings-test-delay.yaml
```

```bash
time curl -s -b "user=jason" "http://$INGRESS_HOST:$INGRESS_PORT/productpage" -o /dev/null
# real  ~6s+

curl -s -b "user=jason" "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -o "Ratings service is currently unavailable"
# matches — reviews' own client-side timeout to ratings is shorter than the
# injected 7s delay, so it gives up and productpage degrades gracefully
# instead of hanging
```

```bash
time curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" -o /dev/null
# real  well under 1s — no cookie, no end-user header, fault never matches
```

The delay is injected on the `ratings` `VirtualService`, matched the same
way as Part C's routing rule (`end-user: jason`) — fault injection and
request routing share the same header-match mechanism, just attached to a
`fault:` block instead of a `route:` weight.

### 10. Swap the delay for an abort

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-ratings-test-abort.yaml
```

```bash
curl -s -b "user=jason" "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -o "Ratings service is currently unavailable"
# matches immediately — no multi-second wait this time

curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -c "glyphicon-star"
# unaffected for everyone else
```

`httpFault.abort` returns an HTTP 500 straight from the sidecar without
ever reaching the real `ratings` pod — useful for testing how a caller
handles a hard failure versus Part 9's slow-but-eventually-answers case.

---

## Part F — Timeouts and retries

### 11. Force a route-level timeout shorter than a known delay

Reapply the delay fault from step 9 (still matches `end-user: jason`), then
add an explicit timeout to the same route:

```yaml
# virtual-service-reviews-timeout.yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: reviews
spec:
  hosts:
    - reviews
  http:
    - route:
        - destination:
            host: reviews
            subset: v1
      timeout: 1s
```

```bash
kubectl apply -f samples/bookinfo/networking/virtual-service-ratings-test-delay.yaml
kubectl apply -f virtual-service-reviews-timeout.yaml

time curl -s -o /dev/null -w "%{http_code}\n" -b "user=jason" \
  "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# real ~1s, not ~7s — Istio's own timeout cut the call short before
# reviews' internal timeout (or the 7s fault) ever got the chance to
```

The `timeout:` field is enforced by the **caller's** sidecar (here,
`productpage`'s proxy waiting on `reviews`) — it's independent of whatever
timeout logic is baked into the application code itself, which is why it
wins the race against the 7s fault.

### 12. Add retries against a flaky upstream

```yaml
# virtual-service-ratings-retry.yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: ratings
spec:
  hosts:
    - ratings
  http:
    - fault:
        abort:
          percentage:
            value: 50
          httpStatus: 500
      route:
        - destination:
            host: ratings
            subset: v1
      retries:
        attempts: 3
        perTryTimeout: 2s
        retryOn: 5xx
```

```bash
kubectl apply -f virtual-service-ratings-retry.yaml

for i in $(seq 1 20); do
  curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" \
    | grep -q "Ratings service is currently unavailable" && echo fail || echo ok
done | sort | uniq -c
# mostly `ok` despite a 50% fault rate baked into the same route
```

The fault (a 50% chance of a `500`) and the retry policy live on the exact
same route — Envoy applies the fault first, and if the result matches
`retryOn: 5xx`, it retries up to 3 times before giving up. Drop the
`retries:` block and rerun the same loop to see the failure rate jump to
roughly 50% — that's the control case proving the retries, not luck, are
what's masking the fault.

---

## Part G — Circuit breaking (bonus)

### 13. Trip a connection-pool limit

```yaml
# destination-rule-ratings-cb.yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: ratings
spec:
  host: ratings
  trafficPolicy:
    connectionPool:
      tcp:
        maxConnections: 1
      http:
        http1MaxPendingRequests: 1
        maxRequestsPerConnection: 1
  subsets:
    - name: v1
      labels:
        version: v1
```

```bash
kubectl apply -f destination-rule-ratings-cb.yaml
```

This replaces (not merges with) the `ratings` `DestinationRule` applied in
step 4 — same object name, same namespace, `apply` overwrites the whole
`spec`. Generate concurrent load from a pod already in the mesh rather than
standing up a new one — `details-v1` works, since it's just calling another
in-mesh Service:

```bash
kubectl exec deploy/details-v1 -c details -- sh -c \
  'for i in $(seq 1 20); do curl -s -o /dev/null -w "%{http_code}\n" http://ratings:9080/ratings/0 & done; wait' \
  | sort | uniq -c
# a mix of 200s and 503s — the 503s are Envoy's own
# "upstream connect error ... reset reason: overflow" rejections, not
# anything ratings' Flask app returned
```

`maxConnections: 1` plus `http1MaxPendingRequests: 1` means only a couple
requests get to actually queue before Envoy starts rejecting locally —
that's the circuit breaker tripping, entirely client-side, before the
request ever reaches the `ratings` pod. `ratings` only runs a single
replica in stock `bookinfo.yaml`, so this demonstrates connection-pool
overflow specifically; it isn't a good demo of `outlierDetection` ejection,
since ejecting the only endpoint just fails closed rather than routing
around a bad one — see the troubleshooting note below if you want to try
that variant anyway.

---

## Cleanup — reset to a known-good baseline

The next runbook (mTLS / `PeerAuthentication` / `AuthorizationPolicy`)
builds on Bookinfo staying exposed through the gateway, so this leaves the
`Gateway` and the base `DestinationRule` subsets in place and only resets
the routing/fault/circuit-breaker overrides layered on top in Parts C–G:

```bash
# back to "all traffic -> v1", overwrites every routing/fault/timeout
# override applied to the `reviews` VirtualService in Parts C, D, F
kubectl apply -f samples/bookinfo/networking/virtual-service-all-v1.yaml

# drop the `ratings` VirtualService entirely — it only existed to carry
# Part E/F's fault-injection and retry rules
kubectl delete virtualservice ratings --ignore-not-found

# back to plain subsets, no trafficPolicy — overwrites Part G's
# connection-pool limits on the `ratings` DestinationRule
kubectl apply -f samples/bookinfo/networking/destination-rule-all.yaml

# local files created in this doc, not part of the istioctl download
rm -f virtual-service-reviews-timeout.yaml virtual-service-ratings-retry.yaml destination-rule-ratings-cb.yaml
```

---

## Troubleshooting notes

- **`/productpage` 404s through the gateway but works via `kubectl exec`:**
  confirm `bookinfo-gateway.yaml` actually applied
  (`kubectl get gateway,virtualservice`) and that `INGRESS_PORT` is the
  `http2`-named port, not `status-port` or `tls` — `kubectl get svc
  istio-ingressgateway -n istio-system -o yaml` shows all of them.
- **Star ratings never change no matter which `virtual-service-reviews-*`
  you apply:** only one `VirtualService` named `reviews` can exist at a
  time in a namespace — reapplying a different sample file **replaces**
  the routing rule, but if an old one somehow got applied under a
  different name (`kubectl get virtualservice`), both would be present and
  Istio's merge behavior across two same-host VirtualServices is not what
  any of these steps assume. Keep it to one `reviews` VirtualService.
- **`end-user: jason` header routing does nothing:** the cookie name has to
  be exactly `user=jason` — `productpage`'s code reads that specific cookie
  and forwards it as the `end-user` header; a differently-named cookie or a
  raw `-H "end-user: jason"` sent straight to `productpage` won't work
  either, since it's `productpage`'s own outbound call to `reviews` that
  sets the header, not anything the ingress gateway inspects.
- **Step 9's delay doesn't produce the "unavailable" message, it just
  hangs for 7s then succeeds:** check `reviews`' own internal timeout to
  `ratings` hasn't drifted from Bookinfo's stock value — some Bookinfo
  image tags changed this. Step 11's explicit `timeout:` sidesteps the
  question entirely by enforcing the cutoff at the mesh level instead of
  depending on the app's internal setting.
- **Part G's `503`s don't show up, everything's `200`:** `-o
  /dev/null -w "%{http_code}\n" ... &` needs `wait` at the end of the same
  `sh -c` string to actually run all 20 curls concurrently rather than
  sequentially — without concurrency there's nothing for
  `maxConnections: 1` to reject.
- **Want to see `outlierDetection` actually eject an endpoint (not just
  connection-pool overflow):** stock `ratings` has one replica, so there's
  nothing to fail over to. Try it against `reviews` instead — it already
  has 3 versions/pods — by adding `outlierDetection` to the `reviews`
  `DestinationRule` and injecting failures against one specific subset;
  expect to need `kubectl scale` up a subset's replica count first for the
  ejection to be visible as "traffic moved to the healthy pods" rather
  than "everything failed."
