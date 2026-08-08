# CKA Homelab: ExternalDNS with Cloudflare

Runbook for deploying [ExternalDNS](https://github.com/kubernetes-sigs/external-dns)
against the kubeadm cluster from [cka-cluster-bootstrap.md](cka-cluster-bootstrap.md),
using Cloudflare as the DNS provider. ExternalDNS watches Kubernetes
resources (Services, Ingresses) and syncs matching DNS records into a
Cloudflare zone automatically — this covers deploying it, configuring both
the `service` and `ingress` sources, and troubleshooting the common failure
modes.

**Account/zone used throughout this doc:**

| Value | ID |
|---|---|
| Cloudflare account ID | `932dc1800cd76e0e3c68980b2caa4b42` |
| Cloudflare zone ID | `d8ba16c6213acae41f1873ba38995cfe` |
| Domain | `kwiatriot.dev` |

Substitute your own values if reusing this runbook for a different zone.

```bash
kubectl get nodes   # sanity check before starting
```

## Checklist

- [ ] Create a scoped Cloudflare API token (Zone:DNS:Edit, Zone:Zone:Read) limited to `kwiatriot.dev`
- [ ] Store the token as a Kubernetes Secret
- [ ] Deploy ExternalDNS with RBAC, scoped to the `kwiatriot.dev` zone
- [ ] Test the `service` source with a NodePort Service
- [ ] Test the `ingress` source with ingress-nginx + an Ingress resource
- [ ] Verify records land in Cloudflare and understand the TXT ownership registry
- [ ] Know how to safely tear down records (policy `upsert-only` vs `sync`)

---

## 0. Prerequisites

- `kwiatriot.dev` already exists as a zone in the Cloudflare account above
  (zone ID `d8ba16c6213acae41f1873ba38995cfe`). If the domain's nameservers
  aren't delegated to Cloudflare yet, ExternalDNS will still happily create
  records in the zone — they just won't resolve publicly until delegation
  finishes. That's fine for this exercise since the target IPs below are
  private homelab addresses anyway.
- A namespace to run ExternalDNS in:

```bash
kubectl create namespace external-dns
```

## 1. Create a scoped Cloudflare API token

Don't use the legacy Global API Key — it has account-wide access. Create a
narrowly-scoped token instead:

1. Cloudflare dashboard → **My Profile → API Tokens → Create Token → Custom Token**.
2. Permissions: **Zone / DNS / Edit** and **Zone / Zone / Read**.
3. Zone Resources: **Include / Specific zone / kwiatriot.dev**.
4. Create the token and copy it — Cloudflare only shows it once.

While you're in the dashboard, the domain overview page for `kwiatriot.dev`
shows the account ID and zone ID in the right sidebar — confirm they match
`932dc1800cd76e0e3c68980b2caa4b42` / `d8ba16c6213acae41f1873ba38995cfe`
before moving on, since a mismatched `--zone-id-filter` later is a common
silent-failure cause.

Verify the token works before wiring it into the cluster:

```bash
curl -s -H "Authorization: Bearer <token>" \
  https://api.cloudflare.com/client/v4/user/tokens/verify
# expect {"result":{"status":"active",...},"success":true,...}
```

## 2. Store the token as a Kubernetes Secret

```bash
kubectl create secret generic cloudflare-api-token \
  -n external-dns \
  --from-literal=api-token='<token>'
```

Keeping this imperative (rather than a committed YAML file) means the token
never touches the working tree or git history.

## 3. RBAC

ExternalDNS needs read access to Services, Pods, EndpointSlices, Ingresses,
and Nodes cluster-wide to compute targets.

Saved as [`manifests/external-dns/cloudflare/rbac.yaml`](../manifests/external-dns/cloudflare/rbac.yaml)
in this repo.

```yaml
# external-dns-rbac.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-dns
  namespace: external-dns
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: external-dns
rules:
  - apiGroups: [""]
    resources: ["services", "pods"]
    verbs: ["get", "watch", "list"]
  - apiGroups: ["discovery.k8s.io"]
    resources: ["endpointslices"]
    verbs: ["get", "watch", "list"]
  - apiGroups: ["extensions", "networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["get", "watch", "list"]
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: external-dns-viewer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: external-dns
subjects:
  - kind: ServiceAccount
    name: external-dns
    namespace: external-dns
```

```bash
kubectl apply -f external-dns-rbac.yaml
```

The upstream [Cloudflare tutorial](https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/cloudflare/)
defaults this ClusterRoleBinding's subject namespace to `default` — since
we're running in `external-dns`, the subject namespace above is changed to
match. A mismatch here is the single most common reason ExternalDNS logs
`forbidden` errors on startup.

## 4. Deploy ExternalDNS

Saved as [`manifests/external-dns/cloudflare/deployment.yaml`](../manifests/external-dns/cloudflare/deployment.yaml)
in this repo (with `--dry-run` still in place, per step 4a below).

```yaml
# external-dns-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: external-dns
  namespace: external-dns
spec:
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: external-dns
  template:
    metadata:
      labels:
        app: external-dns
    spec:
      serviceAccountName: external-dns
      containers:
        - name: external-dns
          image: registry.k8s.io/external-dns/external-dns:v0.21.0
          args:
            - --source=service
            - --source=ingress
            - --provider=cloudflare
            - --domain-filter=kwiatriot.dev
            - --zone-id-filter=d8ba16c6213acae41f1873ba38995cfe
            - --registry=txt
            - --txt-owner-id=beatslab-k8s
            - --policy=upsert-only
            # start read-only the first time through — see step 4a
            - --dry-run
          env:
            - name: CF_API_TOKEN
              valueFrom:
                secretKeyRef:
                  name: cloudflare-api-token
                  key: api-token
```

Notes on the non-obvious flags:

- **`--zone-id-filter`** scopes every Cloudflare API call to this one zone,
  so even though the token is already zone-scoped, ExternalDNS never lists
  other zones on the account either.
- **`--registry=txt` / `--txt-owner-id`** — ExternalDNS writes a matching
  `TXT` record (`external-dns-<record>`) next to every record it creates,
  recording an owner ID. This is how it tells "records I manage" apart from
  records you or someone else created by hand, and prevents two ExternalDNS
  instances (or a stale one) from fighting over the same record. Pick a
  unique owner ID per cluster/instance — `beatslab-k8s` here.
- **`--policy=upsert-only`** — ExternalDNS creates/updates records but never
  deletes them, even if the owning Service/Ingress is deleted. This is the
  safer default for a homelab zone that might have other manually-created
  records; `--policy=sync` (the actual default) is the one that deletes
  records when the source object disappears — switch to it deliberately in
  step 6 once you trust the setup.

### 4a. Dry-run first

Apply with `--dry-run` still in the args above, then watch the logs before
letting it touch real records:

```bash
kubectl apply -f external-dns-deployment.yaml
kubectl logs -n external-dns deploy/external-dns -f
```

Look for lines like `level=info msg="Would create A record ..."` — once
that matches what you expect, remove the `--dry-run` line from
`external-dns-deployment.yaml` and re-apply:

```bash
kubectl apply -f external-dns-deployment.yaml
```

## 5. Test the `service` source

ExternalDNS's `service` source natively supports `NodePort` Services: it
reads every backing node's `status.addresses` and creates one A record per
address — no cloud load balancer or MetalLB required, which matters here
since this cluster has neither.

```yaml
# nodeport-demo.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nodeport-demo
  namespace: external-dns
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nodeport-demo
  template:
    metadata:
      labels:
        app: nodeport-demo
    spec:
      containers:
        - name: nginx
          image: nginx
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: nodeport-demo
  namespace: external-dns
  annotations:
    external-dns.alpha.kubernetes.io/hostname: nodeport-demo.kwiatriot.dev
    external-dns.alpha.kubernetes.io/ttl: "120"
spec:
  type: NodePort
  selector:
    app: nodeport-demo
  ports:
    - port: 80
      targetPort: 80
```

```bash
kubectl apply -f nodeport-demo.yaml
kubectl logs -n external-dns deploy/external-dns -f   # watch it pick up the new hostname
```

Since node addresses on this cluster are private LAN IPs (`10.0.31.5x`),
expect one A record per node all pointing at `10.0.31.0/24` addresses —
that's correct NodePort behavior, not a bug.

## 6. Test the `ingress` source

The `ingress` source needs an ingress controller, which isn't deployed
anywhere else in this repo. Install ingress-nginx as a `NodePort` (no
MetalLB in this cluster, so a `LoadBalancer`-type Service would stay
`Pending` forever):

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/baremetal/deploy.yaml
```

`NodePort` Services never populate `Ingress.status.loadBalancer`, which is
where ExternalDNS's `ingress` source normally reads its target from — so
without more config, Ingress objects would produce zero DNS targets. Point
the controller at a specific node IP instead with `--publish-status-address`,
which forces that address into every Ingress's status regardless of Service
type:

```bash
kubectl patch deployment ingress-nginx-controller -n ingress-nginx --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--publish-status-address=10.0.31.54"}]'
```

(`10.0.31.54` is `k8s-worker-1` — see [README.md](../README.md) for the full
node table; any single node's IP works as long as it's reachable from
wherever you resolve DNS against later.)

Now create an Ingress:

```yaml
# ingress-demo.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ingress-demo
  namespace: external-dns
  annotations:
    external-dns.alpha.kubernetes.io/cloudflare-proxied: "false"
spec:
  ingressClassName: nginx
  rules:
    - host: ingress-demo.kwiatriot.dev
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: nodeport-demo
                port:
                  number: 80
```

```bash
kubectl apply -f ingress-demo.yaml
kubectl get ingress -n external-dns ingress-demo -o jsonpath='{.status.loadBalancer.ingress}'
# should show 10.0.31.54 once ingress-nginx picks up --publish-status-address
kubectl logs -n external-dns deploy/external-dns -f
```

The `cloudflare-proxied: "false"` annotation is explicit here on purpose —
Cloudflare's orange-cloud proxy expects a publicly reachable origin, and
`10.0.31.54` is a private LAN address. Leaving a record proxied against a
private IP creates a record Cloudflare's edge can never actually reach.

## 7. Verify records in Cloudflare

```bash
curl -s -H "Authorization: Bearer <token>" \
  "https://api.cloudflare.com/client/v4/zones/d8ba16c6213acae41f1873ba38995cfe/dns_records?name=nodeport-demo.kwiatriot.dev" \
  | jq '.result[] | {type, name, content, ttl, proxied}'
```

Or check the dashboard directly: DNS → Records for `kwiatriot.dev`. You
should see the `A` record(s) plus the paired `TXT` ownership record
(`external-dns-nodeport-demo.kwiatriot.dev` or similar, content includes
`heritage=external-dns,external-dns/owner=beatslab-k8s`).

## Cleanup

With `--policy=upsert-only`, deleting the Kubernetes objects does **not**
remove the DNS records — that's the point of that policy. Remove the
Kubernetes resources and the DNS records separately:

```bash
kubectl delete -f ingress-demo.yaml
kubectl delete -f nodeport-demo.yaml
kubectl delete -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/baremetal/deploy.yaml

# then delete the orphaned records via the API or dashboard, e.g.:
curl -s -X DELETE -H "Authorization: Bearer <token>" \
  "https://api.cloudflare.com/client/v4/zones/d8ba16c6213acae41f1873ba38995cfe/dns_records/<record-id>"
```

To tear down ExternalDNS itself:

```bash
kubectl delete -f external-dns-deployment.yaml
kubectl delete -f external-dns-rbac.yaml
kubectl delete namespace external-dns
```

If you want to try `--policy=sync` instead (records get deleted
automatically when the source object goes away), do it as a deliberate,
separate exercise on throwaway records only — not on anything you'd mind
losing.

## Troubleshooting notes specific to this environment

- **Logs show `msg="failed to list zones" ... code:9109` (authentication
  error):** the Secret key name doesn't match the Deployment's
  `secretKeyRef.key`, or the token was pasted with a trailing newline from
  copy-paste. Re-verify with the `tokens/verify` curl in step 1, and
  `kubectl get secret cloudflare-api-token -n external-dns -o jsonpath='{.data.api-token}' | base64 -d | cat -A`
  to check for a stray `$` (newline) at the end.
- **Token verifies fine but ExternalDNS still can't see the zone:** the
  token's Zone Resources scope doesn't include `kwiatriot.dev`, or
  `--zone-id-filter` doesn't match the zone ID shown in the dashboard —
  double-check against `932dc1800cd76e0e3c68980b2caa4b42` /
  `d8ba16c6213acae41f1873ba38995cfe` from step 1.
- **Pod logs show `forbidden: User "system:serviceaccount:external-dns:external-dns" cannot list resource "ingresses"`:**
  the ClusterRoleBinding subject namespace doesn't match where the
  ServiceAccount actually lives — this repo's manifests use `external-dns`,
  not the `default` namespace from the upstream tutorial. Confirm with
  `kubectl get clusterrolebinding external-dns-viewer -o yaml`.
- **Record never appears despite correct annotation and no errors in
  logs:** check `--domain-filter` — it must match the hostname's suffix
  exactly (`kwiatriot.dev` matches `foo.kwiatriot.dev` but not a completely
  different domain). Also check whether a record with that name already
  exists in Cloudflare *without* a matching TXT ownership record — the TXT
  registry refuses to touch records it doesn't recognize as its own, logged
  as `msg="record already exists and is not owned"`. Either delete the
  stray record manually or pick a different hostname.
- **Deleted the Service/Ingress but the DNS record is still there:** expected
  under `--policy=upsert-only` (the default in this runbook) — see Cleanup
  above for how to remove records manually. If you're on `--policy=sync`
  instead and this still happens, the TXT ownership record is probably
  missing or was edited, which makes ExternalDNS treat the A record as
  unowned and leave it alone rather than delete it.
- **Ingress source produces no record even though the Service source
  works fine:** check
  `kubectl get ingress -n external-dns ingress-demo -o jsonpath='{.status.loadBalancer.ingress}'`
  — if it's empty, `--publish-status-address` either wasn't applied to the
  ingress-nginx Deployment or hasn't rolled out yet
  (`kubectl rollout status deploy/ingress-nginx-controller -n ingress-nginx`).
  The `ingress` source reads target IPs from Ingress status, not from the
  ingress-nginx Service directly.
- **A record was created pointing at a private `10.0.31.x` address and
  proxied traffic through Cloudflare fails (521/522 errors):** the
  `cloudflare-proxied` annotation/flag was left on for a private-IP target.
  Cloudflare's edge can't reach RFC1918 addresses — leave records unproxied
  (grey cloud) for anything pointing into this homelab's private subnet.
- **`429` / rate-limit errors from Cloudflare in the logs:** unlikely with
  a single small zone, but if it happens, raise
  `--cloudflare-dns-records-per-page` (up to 5000) so ExternalDNS fetches
  the full zone in fewer requests, per Cloudflare's
  [1,200 requests / 5 minutes](https://developers.cloudflare.com/fundamentals/api/reference/limits/)
  global limit.
