# ICA Runbook: Security — PeerAuthentication (mTLS) and AuthorizationPolicy

Runbook for the "Security" corner of the ICA syllabus — mesh mTLS modes and
identity-based access control, picking up where
[ica-traffic-management-practice.md](ica-traffic-management-practice.md)
left the cluster: Bookinfo deployed in `default`, exposed through the Istio
ingress gateway, all traffic pinned back to `reviews` v1. This doc doesn't
touch routing again — it layers transport security (`PeerAuthentication`,
`DestinationRule` TLS mode) and L7 access control (`AuthorizationPolicy`)
on top of that same call graph: gateway → `productpage` → `details` /
`reviews` → `ratings`.

The core distinction this doc is built around: **mTLS proves identity and
encrypts the connection; `AuthorizationPolicy` decides what a proven
identity is allowed to do.** They're independently configured and
independently testable, and the exam draws a hard line between them — Part
F exists specifically to demonstrate a request that passes mTLS but still
gets a 403.

## Prerequisites

- Bookinfo + gateway from `ica-traffic-management-practice.md`, reset to
  its cleanup state (`reviews` VirtualService → all v1, base
  `DestinationRule` subsets, `Gateway` still applied)
- `$INGRESS_HOST` / `$INGRESS_PORT` from that doc's Part A, or re-derive:

```bash
INGRESS_HOST=10.0.31.54   # k8s-worker-1
INGRESS_PORT=$(kubectl -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.spec.ports[?(@.name=="http2")].nodePort}')

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 200 — confirms the prior doc's state is intact before starting
```

## Checklist

- [ ] Confirm the mesh default (`PERMISSIVE`) accepts plaintext from a non-meshed client
- [ ] Enforce `STRICT` mTLS at the namespace level and re-test that client
- [ ] Apply an explicit `ISTIO_MUTUAL` `DestinationRule` and see how it relates to auto mTLS
- [ ] Default-deny with an empty `AuthorizationPolicy`, then rebuild the call graph with scoped `ALLOW` rules
- [ ] Prove mTLS success and authorization failure are independent (a meshed client that still gets 403'd)
- [ ] (Bonus) `RequestAuthentication` — reject requests at the gateway without a valid JWT

---

## Part A — Confirm the default: PERMISSIVE, mesh-wide

### 1. Check the effective mTLS mode without any PeerAuthentication object applied

```bash
kubectl get peerauthentication -A
# No resources found — nothing has been applied yet in this cluster

istioctl x describe pod "$(kubectl get pod -l app=productpage -o jsonpath='{.items[0].metadata.name}')"
```

Look for the `PeerAuthentication` section in the output — with nothing
applied, it falls back to the mesh's built-in default, `PERMISSIVE`. That
mode accepts **both** mTLS and plaintext on the same port simultaneously;
it's what lets a freshly-meshed app keep working while sidecars are still
being rolled out fleet-wide, which is also why it's the install default
rather than `STRICT`.

---

## Part B — Prove plaintext still works under PERMISSIVE

### 2. Stand up a client with no sidecar

```bash
kubectl create namespace mtls-test
kubectl get namespace mtls-test -L istio-injection   # blank — deliberately not labeled

kubectl run curl-plain -n mtls-test --image=curlimages/curl:8.10.1 --restart=Never -- sleep 3600
kubectl wait pod/curl-plain -n mtls-test --for=condition=Ready --timeout=60s
kubectl get pod curl-plain -n mtls-test   # 1/1 — no istio-proxy, this pod is outside the mesh
```

### 3. Curl productpage directly, bypassing the gateway entirely

```bash
kubectl exec -n mtls-test curl-plain -- \
  curl -s -o /dev/null -w "%{http_code}\n" http://productpage.default.svc.cluster.local:9080/productpage
# 200
```

This succeeds in plain HTTP — `curl-plain` has no Envoy sidecar to speak
mTLS with, and `productpage`'s sidecar, still in `PERMISSIVE` mode, accepts
the unencrypted connection anyway. This is the baseline the next part
breaks on purpose.

---

## Part C — Enforce STRICT mTLS at the namespace level

### 4. Apply a namespace-wide PeerAuthentication

```yaml
# peer-authentication-strict.yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: default
spec:
  mtls:
    mode: STRICT
```

```bash
kubectl apply -f peer-authentication-strict.yaml
```

A `PeerAuthentication` named `default` with no `selector` applies to every
workload in that namespace — this is the standard naming convention Istio
docs use for a namespace-wide policy specifically so its scope is
unambiguous at a glance.

### 5. Re-test both clients

```bash
kubectl exec -n mtls-test curl-plain -- \
  curl -s -o /dev/null -w "%{http_code}\n" --max-time 5 http://productpage.default.svc.cluster.local:9080/productpage
# 000 — connection reset, no HTTP response at all

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 200 — unaffected
```

`curl-plain` now fails outright — `productpage`'s sidecar rejects the
plaintext handshake before HTTP is even in play, hence `000` rather than
any HTTP status. The ingress gateway path still works because the gateway
pod is itself meshed (it got a sidecar at Istio install time); its Envoy
automatically upgrades the connection to mTLS using its own workload
certificate, which is what "auto mTLS" means in practice — nothing in the
`Gateway`/`VirtualService` YAML mentions TLS at all.

```bash
istioctl x describe pod "$(kubectl get pod -l app=productpage -o jsonpath='{.items[0].metadata.name}')"
# PeerAuthentication now reports Mode: STRICT
```

---

## Part D — Explicit ISTIO_MUTUAL DestinationRule

### 6. Apply the mTLS variant of the Bookinfo DestinationRules

```bash
diff samples/bookinfo/networking/destination-rule-all.yaml \
     samples/bookinfo/networking/destination-rule-all-mtls.yaml
```

The only difference is a `trafficPolicy: { tls: { mode: ISTIO_MUTUAL } }`
block added to each `DestinationRule` — this is the deferred file
referenced back in `ica-traffic-management-practice.md`'s Part B.

```bash
kubectl apply -f samples/bookinfo/networking/destination-rule-all-mtls.yaml
kubectl get destinationrule reviews -o jsonpath='{.spec.trafficPolicy}'
```

With Part C's `STRICT` `PeerAuthentication` already in place, this step is
functionally a no-op — auto mTLS already had every in-mesh
`DestinationRule` using `ISTIO_MUTUAL` implicitly, since Istio's control
plane won't configure a client to originate plaintext toward a workload it
already knows requires `STRICT`. The reason to know the explicit form
anyway: `PeerAuthentication` controls what a *server* sidecar accepts,
`DestinationRule`'s `tls.mode` controls what a *client* sidecar originates
— they're different objects governing different ends of the same
connection, and the exam tests both independently of whether auto mTLS
happens to make one of them redundant in a given cluster.

---

## Part E — Default-deny, then rebuild the call graph with AuthorizationPolicy

### 7. Deny everything in the namespace

```yaml
# authz-deny-all.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: deny-all
  namespace: default
spec: {}
```

```bash
kubectl apply -f authz-deny-all.yaml

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 403
```

An empty `spec` with no `selector` applies to every workload in the
namespace; `action` defaults to `ALLOW`, but an `ALLOW` policy with no
`rules` at all matches nothing — the net effect is "nothing is explicitly
permitted, so nothing is permitted." This is the standard Istio
default-deny pattern, and it's why every hop below needs its own `ALLOW`
rule to work again.

### 8. Look up the ServiceAccount identities this call graph actually uses

```bash
kubectl get sa -n istio-system | grep -i ingressgateway
kubectl get sa -n default
kubectl get cm istio -n istio-system -o jsonpath='{.data.mesh}' | grep -i trustDomain
# no output — trust domain was never overridden at install, so it's the
# default `cluster.local`; principals below are built from that
```

Bookinfo's own manifest gives each Deployment its own ServiceAccount
(`bookinfo-productpage`, `bookinfo-reviews`, `bookinfo-ratings`,
`bookinfo-details`), and the `demo` profile's ingress gateway runs as
`istio-ingressgateway-service-account` in `istio-system` — confirm both
against the output above before continuing, since a typo'd principal
string here just fails silently (request denied, no error explaining why).

### 9. Allow the gateway to reach productpage

```yaml
# authz-allow-ingress-productpage.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-ingress-to-productpage
  namespace: default
spec:
  selector:
    matchLabels:
      app: productpage
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"]
      to:
        - operation:
            methods: ["GET"]
```

```bash
kubectl apply -f authz-allow-ingress-productpage.yaml

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 200 for the page shell, but details/reviews panels are still missing —
# productpage itself is reachable now, but its own outbound calls are
# still hitting Part 7's deny-all
```

### 10. Allow productpage → details and productpage → reviews

```yaml
# authz-allow-productpage-fanout.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-productpage-to-details
  namespace: default
spec:
  selector:
    matchLabels:
      app: details
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/default/sa/bookinfo-productpage"]
      to:
        - operation:
            methods: ["GET"]
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-productpage-to-reviews
  namespace: default
spec:
  selector:
    matchLabels:
      app: reviews
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/default/sa/bookinfo-productpage"]
      to:
        - operation:
            methods: ["GET"]
```

```bash
kubectl apply -f authz-allow-productpage-fanout.yaml

curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -o "Book Details"
# matches — details panel back

curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -o "Ratings service is currently unavailable"
# still matches — reviews itself renders, but its call to ratings is
# still blocked, same "degrades gracefully" message as the fault-injection
# doc, this time caused by AuthorizationPolicy instead of a fault
```

### 11. Allow reviews → ratings and confirm the full page renders

```yaml
# authz-allow-reviews-ratings.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-reviews-to-ratings
  namespace: default
spec:
  selector:
    matchLabels:
      app: ratings
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/default/sa/bookinfo-reviews"]
      to:
        - operation:
            methods: ["GET"]
```

```bash
kubectl apply -f authz-allow-reviews-ratings.yaml

curl -s "http://$INGRESS_HOST:$INGRESS_PORT/productpage" | grep -c "glyphicon-star"
# 0 — reviews is still pinned to v1 (no stars is correct here, not a
# failure) but "Ratings service is currently unavailable" is gone,
# confirming reviews->ratings now succeeds
```

Every hop in the call graph now has exactly the access it needs and
nothing more — this is the shape the exam is testing: not "does mTLS
work," but "can you express least-privilege access with
`AuthorizationPolicy` without breaking the app."

---

## Part F — mTLS success, authorization failure: proving they're independent

### 12. Mesh the test namespace and retry from inside the mesh

```bash
kubectl label namespace mtls-test istio-injection=enabled
kubectl delete pod curl-plain -n mtls-test   # recreate to pick up the sidecar

kubectl run curl-mesh -n mtls-test --image=curlimages/curl:8.10.1 --restart=Never -- sleep 3600
kubectl wait pod/curl-mesh -n mtls-test --for=condition=Ready --timeout=60s
kubectl get pod curl-mesh -n mtls-test   # 2/2 — sidecar present this time
```

```bash
kubectl exec -n mtls-test curl-mesh -c curl-mesh -- \
  curl -s -o /dev/null -w "%{http_code}\n" http://productpage.default.svc.cluster.local:9080/productpage
# 403, not 000
```

This is the point of the whole doc. `curl-mesh` now has a sidecar and a
valid workload certificate — the mTLS handshake with `productpage`
succeeds this time (no `000`, no reset). It still gets rejected, but now
with an actual HTTP `403` from Envoy's RBAC filter, because its identity is
`cluster.local/ns/mtls-test/sa/default`, which appears in none of Part E's
`ALLOW` policies. Compare directly against step 5's `000`: that was a
transport-layer failure (no mTLS at all); this is an authorization-layer
failure (mTLS succeeded, the identity just isn't permitted).

---

## Part G — RequestAuthentication (bonus): JWT at the gateway

### 13. Require a valid JWT on requests to productpage

Istio's own test fixtures ship a throwaway JWKS/signing key pair used
across its security examples — fine for a homelab, never for anything
real:

```yaml
# request-authentication-productpage.yaml
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: productpage-jwt
  namespace: default
spec:
  selector:
    matchLabels:
      app: productpage
  jwtRules:
    - issuer: "testing@secure.istio.io"
      jwksUri: "https://raw.githubusercontent.com/istio/istio/release-1.29/security/tools/jwt/samples/jwks.json"
```

```bash
kubectl apply -f request-authentication-productpage.yaml

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 200 — RequestAuthentication alone only *validates* a JWT if one is
# present; a request with no token at all is still allowed unless a
# matching AuthorizationPolicy explicitly requires one
```

`RequestAuthentication` on its own never rejects a tokenless request — it
just makes `request.auth.claims.*` available for an `AuthorizationPolicy`
to key off of, and rejects a request that presents a **bad** token. Pair
it with a rule requiring a claim to actually enforce "must have a valid
JWT":

```yaml
# authz-require-jwt.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: require-jwt-productpage
  namespace: default
spec:
  selector:
    matchLabels:
      app: productpage
  action: DENY
  rules:
    - from:
        - source:
            notRequestPrincipals: ["*"]
```

```bash
kubectl apply -f authz-require-jwt.yaml

curl -s -o /dev/null -w "%{http_code}\n" "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 403 — no token presented at all

TOKEN=$(curl -s https://raw.githubusercontent.com/istio/istio/release-1.29/security/tools/jwt/samples/demo.jwt)
curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $TOKEN" \
  "http://$INGRESS_HOST:$INGRESS_PORT/productpage"
# 200 — valid signature, valid issuer, request principal now set
```

`notRequestPrincipals: ["*"]` matches any request that has **no** verified
JWT principal — a `DENY` on that condition is the idiomatic Istio pattern
for "authentication required," since `RequestAuthentication` intentionally
has no "reject if missing" knob of its own.

---

## Cleanup

```bash
kubectl delete namespace mtls-test

kubectl delete authorizationpolicy deny-all allow-ingress-to-productpage \
  allow-productpage-to-details allow-productpage-to-reviews \
  allow-reviews-to-ratings require-jwt-productpage --ignore-not-found -n default
kubectl delete requestauthentication productpage-jwt --ignore-not-found -n default
kubectl delete peerauthentication default --ignore-not-found -n default

# back to the plain (non-mtls-labeled) DestinationRule subsets from the
# traffic-management doc, so that doc's baseline is exactly restored
kubectl apply -f samples/bookinfo/networking/destination-rule-all.yaml

rm -f peer-authentication-strict.yaml authz-deny-all.yaml \
  authz-allow-ingress-productpage.yaml authz-allow-productpage-fanout.yaml \
  authz-allow-reviews-ratings.yaml request-authentication-productpage.yaml \
  authz-require-jwt.yaml
```

The `Gateway`/`VirtualService` exposure from the traffic-management doc is
untouched by any of this — mTLS and `AuthorizationPolicy` operate beneath
routing, not instead of it.

## Troubleshooting notes

- **Step 3 (`curl-plain`, pre-`STRICT`) returns something other than
  `200`:** confirm `mtls-test` really has no `istio-injection` label
  (`kubectl get ns mtls-test -L istio-injection`) — if it somehow picked up
  the label before the pod was created, `curl-plain` would have a sidecar
  and this step would no longer be testing what it claims to.
- **Step 5's plaintext client gets a `503`/`upstream connect error`
  instead of `000`:** both indicate the same underlying rejection: a TLS
  handshake failure surfaces differently depending on exactly how far the
  plaintext bytes got before Envoy dropped them. Either result confirms
  `STRICT` is working; don't read anything into the specific code/message.
- **Step 9 succeeds but the page still 403s downstream:** `AuthorizationPolicy`
  rules are evaluated per-workload independently — an `ALLOW` on
  `productpage` says nothing about `details`, `reviews`, or `ratings`.
  Expect to need one policy per hop, which is exactly what steps 9–11 walk
  through in order.
- **A principal string looks right but the policy still denies
  everything:** the most common typo is the namespace segment —
  `cluster.local/ns/default/sa/bookinfo-reviews`, not
  `cluster.local/ns/istio-system/sa/bookinfo-reviews` or a bare
  `bookinfo-reviews`. There's no validation error for a principal that
  matches nothing; it just never grants access. `istioctl x describe pod
  <pod>` on the *destination* workload lists which `AuthorizationPolicy`
  objects apply to it, which narrows down whether the policy attached at
  all before you start second-guessing the principal string.
- **Step 12's `curl-mesh` gets `000` instead of the expected `403`:**
  means it isn't actually meshed yet — confirm `2/2` in `kubectl get pod
  curl-mesh -n mtls-test` before exec'ing into it; the pod had to be
  **recreated** after the namespace label was added, since the injection
  webhook only fires at pod creation (same caveat as step 4 of the install
  doc).
- **Step 13's JWT request still 403s with a valid `$TOKEN`:** check the
  token actually downloaded (`echo $TOKEN | cut -d. -f2 | base64 -d`
  should show JSON with `"iss": "testing@secure.istio.io"`) — a failed
  `curl` to the raw GitHub URL silently leaves `$TOKEN` empty, and an empty
  bearer token is indistinguishable from no token at all to the
  `notRequestPrincipals: ["*"]` rule.
