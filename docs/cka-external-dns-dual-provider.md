# CKA Homelab: ExternalDNS with Two Providers (Route53 + Cloudflare)

Follow-up to [cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md). That doc
runs a single ExternalDNS instance against one Cloudflare zone. This one answers a
narrower question: **can ExternalDNS manage records in both AWS Route53 and Cloudflare
for the same domain at the same time**, mirroring the production DNS chain
(`R53 → Cloudflare (WAF/bot) → ELB → pod`)?

**Short answer: yes, but not as one instance.** ExternalDNS is architecturally
one-provider-per-process — a single Deployment takes exactly one `--provider` flag.
"Managing two providers" means running **two independent ExternalDNS Deployments** in
the same cluster, each owning its own provider/zone/TXT-registry, that happen to
cooperate on the same set of hostnames.

**Account/zone/domain used throughout this doc:**

| Value | ID / Name |
|---|---|
| Cloudflare account ID | `932dc1800cd76e0e3c68980b2caa4b42` |
| Cloudflare zone ID | `824fe377ba1ed9164defb16c0238edae` |
| Cloudflare zone domain | `kwiatriot.com` — on a **Business/Enterprise** plan, using **CNAME (Partial) setup** |
| AWS Route53 domain | `kwiatriot.com` (hosted zone ID: look up in step 1) |

> ⚠️ **This is your production apex domain.** Everything below defaults to
> `--policy=upsert-only` (create/update, never delete) and a clearly-prefixed test
> hostname, specifically so a home-cluster experiment can't touch or remove real
> records. Read the [Safety / blast radius](#safety--blast-radius) section before
> applying anything.

---

## Why this needs two ExternalDNS instances, and why R53 needs a CNAME too

Since the Cloudflare zone is on **CNAME (Partial) setup**, Route53 stays the
authoritative nameserver for `kwiatriot.com` — you did *not* delegate the zone's
nameservers to Cloudflare. Cloudflare only sees traffic for a given hostname if you
explicitly opt that hostname in from the R53 side. Concretely, for a hostname like
`app.kwiatriot.com` to be proxied through Cloudflare (WAF, bot management) and reach
the ELB, two records have to exist, in two different systems:

1. **In Cloudflare** (zone `824fe377ba1ed9164defb16c0238edae`): a normal `A`/`CNAME`
   record, `app.kwiatriot.com` → the ELB hostname, with `proxied: true`. This is the
   record that actually tracks where the workload currently lives — exactly what the
   existing Cloudflare-only runbook already automates.
2. **In Route53**: a `CNAME` record, `app.kwiatriot.com` → `app.kwiatriot.com.cdn.cloudflare.net`.
   This is the record that tells the public resolver "for this name, go ask
   Cloudflare's edge, not the ELB directly." It's how CNAME (Partial) setup routes
   traffic into Cloudflare without full zone delegation.

The R53 record's target is a **deterministic string** — always `<hostname>.cdn.cloudflare.net`
— and it never changes even as the backend ELB/IP changes; only the Cloudflare-side
record needs to track the workload. That distinction shapes the design below: the
Cloudflare instance uses ExternalDNS's normal `ingress`/`service` sources (it needs to
observe real cluster state), while the Route53 instance uses the `crd` source and
`DNSEndpoint` objects (it's just declaring a fixed, derived pointer — nothing to
observe).

```
client resolver
      │
      ▼
Route53 (authoritative NS for kwiatriot.com)
   app.kwiatriot.com  CNAME  app.kwiatriot.com.cdn.cloudflare.net   ← external-dns-aws (crd source)
      │
      ▼
Cloudflare edge (WAF / bot management, CNAME-Partial zone)
   app.kwiatriot.com  A/CNAME  <elb-hostname>  proxied=true         ← external-dns-cloudflare (ingress/service source)
      │
      ▼
   ELB → Service → Pod
```

## Safety / blast radius

- Both instances below run with `--policy=upsert-only` — deleting the demo
  Service/Ingress/DNSEndpoint will **not** delete the DNS records. This is
  deliberate; don't switch to `--policy=sync` against this zone from a home cluster.
- Scope the IAM policy's `Resource` to the specific hosted zone ARN (step 1), not a
  wildcard — a stray credential leak or misconfigured `--domain-filter` can then only
  ever touch this one zone.
- Use a hostname prefix that couldn't plausibly collide with anything real, e.g.
  `dualdns-demo.kwiatriot.com` (used throughout this doc). Change it if that's ever
  going to be a real record.
- Give each instance its own `--txt-owner-id` (`beatslab-k8s-cf` /
  `beatslab-k8s-aws-r53` below) — the TXT registry is what stops ExternalDNS from
  touching records it didn't create itself.
- If you want zero shared blast radius with production instead of relying on the
  above, delegate a subdomain (e.g. `homelab.kwiatriot.com` via NS records from the
  root zone to a brand-new hosted zone) and point `--domain-filter` /
  `--aws-zone-type` at just that hosted zone. Optional — not done in this doc, since
  the account/zone IDs given point at the production apex directly.

## Checklist

- [ ] Look up the Route53 hosted zone ID for `kwiatriot.com`
- [ ] Create a least-privilege IAM user/policy scoped to that one hosted zone
- [ ] Store the AWS credentials as a Secret
- [ ] Install the `DNSEndpoint` CRD
- [ ] Extend RBAC to cover both instances
- [ ] Deploy `external-dns-cloudflare` (ingress/service sources → Cloudflare zone)
- [ ] Deploy `external-dns-aws` (crd source → Route53 zone)
- [ ] Exercise both with one demo Ingress + one DNSEndpoint
- [ ] Verify the record pair lands correctly and each instance ignores the other's zone
- [ ] Know how to tear it down

## 0. Prerequisites

- The Cloudflare-only exercise's namespace and RBAC
  ([cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md)) — reused here.
  If that Deployment is still running against `kwiatriot.dev`, it's unaffected by
  anything below (different zone, different owner ID); no need to tear it down.
- AWS CLI configured with an identity that can create IAM users/policies:

```bash
aws sts get-caller-identity
```

## 1. Look up the Route53 hosted zone ID

```bash
aws route53 list-hosted-zones-by-name \
  --dns-name kwiatriot.com \
  --query "HostedZones[?Name=='kwiatriot.com.']" --output table
```

Note the `Id` (looks like `/hostedzone/Z0123456789ABCDEFGHIJ` — you only need the
`Z...` part). This is `<HOSTED_ZONE_ID>` in every step below.

## 2. Create a least-privilege IAM policy and user

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "route53:ChangeResourceRecordSets",
        "route53:ListResourceRecordSets",
        "route53:ListTagsForResources"
      ],
      "Resource": ["arn:aws:route53:::hostedzone/<HOSTED_ZONE_ID>"]
    },
    {
      "Effect": "Allow",
      "Action": ["route53:ListHostedZones"],
      "Resource": ["*"]
    }
  ]
}
```

`ListHostedZones` can't be scoped to one zone (it's an account-level list call), but
`ChangeResourceRecordSets` — the one that actually writes records — is pinned to the
single hosted zone ARN. This is the same shape as the [upstream AWS
tutorial](https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/aws/),
narrowed to one zone instead of `hostedzone/*`.

```bash
aws iam create-policy \
  --policy-name external-dns-homelab-r53 \
  --policy-document file://external-dns-r53-policy.json

aws iam create-user --user-name external-dns-homelab

aws iam attach-user-policy \
  --user-name external-dns-homelab \
  --policy-arn arn:aws:iam::<ACCOUNT_ID>:policy/external-dns-homelab-r53

aws iam create-access-key --user-name external-dns-homelab
```

Save the `AccessKeyId` / `SecretAccessKey` from the last command — like the
Cloudflare token, it's shown once. This is a **static IAM user**, not IRSA, because
this is a home cluster, not EKS — see [Production notes](#production-notes) for the
EKS equivalent.

## 3. Store the AWS credentials as a Secret

```bash
kubectl create secret generic aws-route53-credentials \
  -n external-dns \
  --from-literal=aws_access_key_id='<AccessKeyId>' \
  --from-literal=aws_secret_access_key='<SecretAccessKey>'
```

## 4. Install the `DNSEndpoint` CRD

The `external-dns-aws` instance below uses `--source=crd`: instead of watching
Services/Ingresses, it watches `DNSEndpoint` objects directly. That's the right fit
here because the R53 record isn't derived from live cluster state (see
[Why this needs two instances](#why-this-needs-two-externaldns-instances-and-why-r53-needs-a-cname-too))
— it's a fixed pointer you declare once per hostname.

```bash
kubectl apply --server-side=true -f \
  https://raw.githubusercontent.com/kubernetes-sigs/external-dns/v0.21.0/config/crd/standard/dnsendpoints.externaldns.k8s.io.yaml
```

Pinned to `v0.21.0` to match the ExternalDNS image tag used in both this doc and
[cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md).

## 5. RBAC for both instances

Extends the ClusterRole from the Cloudflare-only doc with the `dnsendpoints` rules,
and binds it to two ServiceAccounts instead of one.

Saved as [`manifests/external-dns/dual-provider/rbac.yaml`](../manifests/external-dns/dual-provider/rbac.yaml)
in this repo.

```yaml
# external-dns-rbac.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-dns-cloudflare
  namespace: external-dns
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-dns-aws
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
  - apiGroups: ["externaldns.k8s.io"]
    resources: ["dnsendpoints"]
    verbs: ["get", "watch", "list"]
  - apiGroups: ["externaldns.k8s.io"]
    resources: ["dnsendpoints/status"]
    verbs: ["update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: external-dns-cloudflare-viewer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: external-dns
subjects:
  - kind: ServiceAccount
    name: external-dns-cloudflare
    namespace: external-dns
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: external-dns-aws-viewer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: external-dns
subjects:
  - kind: ServiceAccount
    name: external-dns-aws
    namespace: external-dns
```

```bash
kubectl apply -f external-dns-rbac.yaml
```

If `cka-external-dns-cloudflare.md`'s single-provider RBAC (ServiceAccount/ClusterRole
both named `external-dns`) is still applied, this is a distinct set of names
(`external-dns-cloudflare`, `external-dns-aws`, plus a redefinition of the shared
`external-dns` ClusterRole with two extra rules) — applying it won't conflict, it
just adds the `dnsendpoints` permissions onto the existing ClusterRole.

## 6. Deploy `external-dns-cloudflare`

Same shape as the single-provider doc, pointed at the `kwiatriot.com` zone instead of
`kwiatriot.dev`, with its own ServiceAccount and TXT owner ID.

```bash
kubectl create secret generic cloudflare-api-token \
  -n external-dns \
  --from-literal=api-token='<cloudflare-token-scoped-to-kwiatriot.com>'
```

(Same token-scoping steps as [cka-external-dns-cloudflare.md § 1](cka-external-dns-cloudflare.md#1-create-a-scoped-cloudflare-api-token) —
Zone:DNS:Edit + Zone:Zone:Read, restricted to the `kwiatriot.com` zone. Skip this if
you're reusing a token that already covers this zone.)

Saved as [`manifests/external-dns/dual-provider/cloudflare-deployment.yaml`](../manifests/external-dns/dual-provider/cloudflare-deployment.yaml)
in this repo.

```yaml
# external-dns-cloudflare-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: external-dns-cloudflare
  namespace: external-dns
spec:
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: external-dns-cloudflare
  template:
    metadata:
      labels:
        app: external-dns-cloudflare
    spec:
      serviceAccountName: external-dns-cloudflare
      containers:
        - name: external-dns
          image: registry.k8s.io/external-dns/external-dns:v0.21.0
          args:
            - --source=service
            - --source=ingress
            - --provider=cloudflare
            - --domain-filter=kwiatriot.com
            - --zone-id-filter=824fe377ba1ed9164defb16c0238edae
            - --registry=txt
            - --txt-owner-id=beatslab-k8s-cf
            - --policy=upsert-only
            - --dry-run   # remove once the log output looks right — step 8
          env:
            - name: CF_API_TOKEN
              valueFrom:
                secretKeyRef:
                  name: cloudflare-api-token
                  key: api-token
```

## 7. Deploy `external-dns-aws`

This one watches `DNSEndpoint` objects, not Services/Ingresses — there's nothing for
it to compute from cluster state, since the target is always `<hostname>.cdn.cloudflare.net`.

Saved as [`manifests/external-dns/dual-provider/aws-deployment.yaml`](../manifests/external-dns/dual-provider/aws-deployment.yaml)
in this repo.

```yaml
# external-dns-aws-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: external-dns-aws
  namespace: external-dns
spec:
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: external-dns-aws
  template:
    metadata:
      labels:
        app: external-dns-aws
    spec:
      serviceAccountName: external-dns-aws
      containers:
        - name: external-dns
          image: registry.k8s.io/external-dns/external-dns:v0.21.0
          args:
            - --source=crd
            - --crd-source-apiversion=externaldns.k8s.io/v1alpha1
            - --crd-source-kind=DNSEndpoint
            - --provider=aws
            - --aws-zone-type=public
            - --domain-filter=kwiatriot.com
            - --zone-id-filter=<HOSTED_ZONE_ID>
            - --registry=txt
            - --txt-owner-id=beatslab-k8s-aws-r53
            - --policy=upsert-only
            - --dry-run   # remove once the log output looks right — step 8
          env:
            - name: AWS_ACCESS_KEY_ID
              valueFrom:
                secretKeyRef:
                  name: aws-route53-credentials
                  key: aws_access_key_id
            - name: AWS_SECRET_ACCESS_KEY
              valueFrom:
                secretKeyRef:
                  name: aws-route53-credentials
                  key: aws_secret_access_key
            - name: AWS_DEFAULT_REGION
              value: us-east-1   # Route53 is global; any valid region string works here
```

Notes on the non-obvious bits:

- **`--zone-id-filter=<HOSTED_ZONE_ID>`** — same purpose as the Cloudflare instance's
  zone-id-filter: scopes every Route53 API call to this one hosted zone, matching the
  IAM policy's resource ARN from step 2. Belt-and-suspenders against a
  `--domain-filter` typo touching the wrong zone.
- **Two different `--txt-owner-id` values, two different zones** — the TXT registries
  never overlap (one lives in Cloudflare's zone, one in Route53's), so there's no
  ownership conflict between the two instances even though they cooperate on the same
  hostnames.
- **No `--publish-status-address` flag here** — that ingress-nginx workaround from the
  Cloudflare-only doc is irrelevant to this instance since it doesn't read Ingress
  status at all (it's not watching Ingresses).

## 8. Dry-run, then go live

```bash
kubectl apply -f external-dns-cloudflare-deployment.yaml
kubectl apply -f external-dns-aws-deployment.yaml
kubectl logs -n external-dns deploy/external-dns-cloudflare -f
kubectl logs -n external-dns deploy/external-dns-aws -f
```

Nothing will log yet — neither instance has a matching source object. Move on to
step 9, watch the logs again, confirm the `Would create ...` lines look right, then
remove `--dry-run` from both Deployment YAMLs and re-apply.

## 9. Exercise both instances with one demo app

Reuses `nodeport-demo` + `ingress-nginx` from
[cka-external-dns-cloudflare.md §§ 5–6](cka-external-dns-cloudflare.md#5-test-the-service-source)
if not already deployed. The new pieces are the Ingress (drives the Cloudflare
instance) and a `DNSEndpoint` (drives the AWS instance) for the same hostname.

```yaml
# dualdns-demo.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: dualdns-demo
  namespace: external-dns
  annotations:
    external-dns.alpha.kubernetes.io/cloudflare-proxied: "false"
spec:
  ingressClassName: nginx
  rules:
    - host: dualdns-demo.kwiatriot.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: nodeport-demo
                port:
                  number: 80
---
apiVersion: externaldns.k8s.io/v1alpha1
kind: DNSEndpoint
metadata:
  name: dualdns-demo-r53-pointer
  namespace: external-dns
spec:
  endpoints:
    - dnsName: dualdns-demo.kwiatriot.com
      recordType: CNAME
      recordTTL: 300
      targets:
        - dualdns-demo.kwiatriot.com.cdn.cloudflare.net
```

```bash
kubectl apply -f dualdns-demo.yaml
kubectl logs -n external-dns deploy/external-dns-cloudflare -f
kubectl logs -n external-dns deploy/external-dns-aws -f
```

`cloudflare-proxied: "false"` here, same as the grey-cloud demo in the Cloudflare-only
doc — **and stronger than that**: this isn't just "the record would be unreachable,"
Cloudflare's API actively refuses to create it. A proxied `A`/`CNAME` record isn't
allowed to point at an RFC1918/private address at all — attempting it fails the whole
batch with `error 9003: Target <ip> is not allowed for a proxied record`, and
`external-dns-cloudflare` logs a `soft error` and retries forever without ever
creating the record. So on this cluster `proxied: "false"` isn't just the safe
choice, it's the only one the API accepts.

That also means this exercise can only prove the two DNS records get created
correctly (and that the AWS/Cloudflare instances don't step on each other) — it can't
prove the CNAME (Partial) setup's actual proxying behavior, since that mechanism only
does anything once the Cloudflare-side record is proxied, which requires a publicly
reachable origin. Validating that end-to-end needs a real public IP behind the
Ingress (e.g. a Cloudflare Tunnel) or running this same exercise against the real EKS
cluster, where the ALB origin is already public.

## 9a. (Optional) Prove the A → CNAME switch before touching EKS

Everything so far produces an `A` record in Cloudflare, because
`ingress-nginx --publish-status-address` is publishing a bare node **IP**
(`10.0.31.54`). In production, the AWS Load Balancer Controller populates
`Ingress.status.loadBalancer.ingress[].hostname` with the ALB's DNS name instead of
an IP — and that distinction is all ExternalDNS looks at. The `ingress` source reads
`status.loadBalancer.ingress[]` and, per entry, writes an `A`/`AAAA` record if it's an
IP or a `CNAME` if it's a hostname. Nothing about `external-dns-cloudflare`'s flags,
RBAC, or the Ingress manifest changes for that — it's the same code path either way.

You can exercise that exact branch on this cluster without EKS, by publishing a
hostname-shaped string instead of the real node IP:

```bash
kubectl get deployment ingress-nginx-controller -n ingress-nginx \
  -o jsonpath='{.spec.template.spec.containers[0].args}'
# find the index of the "--publish-status-address=10.0.31.54" entry, then:
kubectl patch deployment ingress-nginx-controller -n ingress-nginx --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/args/<INDEX>","value":"--publish-status-address=fake-alb-1234567890.us-east-1.elb.amazonaws.com"}]'
```

(Or `kubectl edit deployment ingress-nginx-controller -n ingress-nginx` and change
the value by hand — simpler than json-patch index math for a one-off test.) The
string doesn't need to resolve anywhere; ExternalDNS just writes whatever's in
`status.hostname` verbatim as the CNAME target. Keep `cloudflare-proxied: "false"` —
this is only proving record *type* selection, and there's no reason to find out
whether Cloudflare's proxied-record validation treats a non-resolving CNAME target
any differently from the private-IP case above.

```bash
kubectl get ingress -n external-dns dualdns-demo -o jsonpath='{.status.loadBalancer.ingress}'
# should now show {"hostname":"fake-alb-...elb.amazonaws.com"} instead of an ip field
kubectl logs -n external-dns deploy/external-dns-cloudflare -f
# expect: action=CREATE ... type=CNAME (or UPDATE, replacing the earlier A record)
```

Revert `--publish-status-address` back to the node IP afterward if you want to keep
using this Ingress for anything else in this cluster.

## 10. Verify

```bash
# Cloudflare side — should show one A/CNAME record, proxied: false, plus its TXT
curl -s -H "Authorization: Bearer <cloudflare-token>" \
  "https://api.cloudflare.com/client/v4/zones/824fe377ba1ed9164defb16c0238edae/dns_records?name=dualdns-demo.kwiatriot.com" \
  | jq '.result[] | {type, name, content, proxied}'

# Route53 side — should show one CNAME pointing at *.cdn.cloudflare.net, plus its TXT
aws route53 list-resource-record-sets \
  --hosted-zone-id <HOSTED_ZONE_ID> \
  --query "ResourceRecordSets[?Name=='dualdns-demo.kwiatriot.com.']"
```

Confirm each instance only touched its own zone: `external-dns-cloudflare`'s logs
should mention only Cloudflare API calls, `external-dns-aws`'s only Route53 calls —
if either shows the other's zone, the `--domain-filter`/`--zone-id-filter` pair on
that Deployment is wrong.

## Cleanup

```bash
kubectl delete -f dualdns-demo.yaml

# upsert-only means the records survive the above — remove them explicitly:
curl -s -X DELETE -H "Authorization: Bearer <cloudflare-token>" \
  "https://api.cloudflare.com/client/v4/zones/824fe377ba1ed9164defb16c0238edae/dns_records/<record-id>"

aws route53 change-resource-record-sets \
  --hosted-zone-id <HOSTED_ZONE_ID> \
  --change-batch '{"Changes":[{"Action":"DELETE","ResourceRecordSet":{"Name":"dualdns-demo.kwiatriot.com.","Type":"CNAME","TTL":300,"ResourceRecords":[{"Value":"dualdns-demo.kwiatriot.com.cdn.cloudflare.net"}]}}]}'
# don't forget the paired TXT records in both zones, same pattern
```

To tear down the ExternalDNS instances themselves:

```bash
kubectl delete -f external-dns-cloudflare-deployment.yaml
kubectl delete -f external-dns-aws-deployment.yaml
kubectl delete -f external-dns-rbac.yaml
kubectl delete secret aws-route53-credentials cloudflare-api-token -n external-dns
```

Revoke the IAM access key and Cloudflare token too if this was a one-off test:

```bash
aws iam delete-access-key --user-name external-dns-homelab --access-key-id <AccessKeyId>
aws iam detach-user-policy --user-name external-dns-homelab --policy-arn arn:aws:iam::<ACCOUNT_ID>:policy/external-dns-homelab-r53
aws iam delete-user --user-name external-dns-homelab
aws iam delete-policy --policy-arn arn:aws:iam::<ACCOUNT_ID>:policy/external-dns-homelab-r53
```

## Troubleshooting notes specific to this setup

- **`external-dns-aws` logs `msg="failed to list zones"` / `AccessDenied`:** the IAM
  policy's `Resource` ARN doesn't match `<HOSTED_ZONE_ID>` exactly, or the access key
  in the Secret is stale. Re-check with
  `aws route53 list-resource-record-sets --hosted-zone-id <HOSTED_ZONE_ID>` using the
  same credentials directly from a shell first.
- **`DNSEndpoint` object applied but nothing shows up in `external-dns-aws` logs:**
  confirm the CRD from step 4 actually installed
  (`kubectl get crd dnsendpoints.externaldns.k8s.io`), and that
  `--crd-source-apiversion`/`--crd-source-kind` match the object's `apiVersion`/`kind`
  exactly (`externaldns.k8s.io/v1alpha1` / `DNSEndpoint`).
- **Both instances claim the same record / fight each other:** shouldn't happen here
  since they write to different provider APIs (Cloudflare vs Route53) with different
  TXT owner IDs — if you see this, you likely pointed both Deployments at the same
  `--provider`, or reused a `--txt-owner-id` between them. Double check each
  Deployment's args against steps 6 and 7.
- **`external-dns-cloudflare` logs `error 9003: Target <ip> is not allowed for a
  proxied record` and retries in a loop without ever creating the record:** the
  Ingress still has `cloudflare-proxied: "true"` against a private LAN target —
  Cloudflare's API rejects proxied records pointing at RFC1918 addresses outright,
  it doesn't create-then-fail-at-request-time. Set the annotation to `"false"` (the
  default used in step 9) and re-apply; see the note there for why this is a hard
  API constraint on this cluster, not just a connectivity issue.
- **Route53 CNAME never resolves anywhere useful when queried directly:** also
  expected — `dualdns-demo.kwiatriot.com.cdn.cloudflare.net` only resolves from
  Cloudflare's own authoritative infrastructure for zones on CNAME (Partial) setup,
  not from arbitrary resolvers querying it as a normal hostname.
- For anything not covered here (token/credential formatting, RBAC namespace
  mismatches, TXT-ownership "record already exists and is not owned" errors), see the
  Troubleshooting section in
  [cka-external-dns-cloudflare.md](cka-external-dns-cloudflare.md#troubleshooting-notes-specific-to-this-environment) —
  it all applies equally to the `external-dns-cloudflare` instance here.

## Differences on EKS

This home-cluster version exists to prove the DNS-automation *shape* is correct
before wiring it into the real EKS cluster. Everything conceptual carries over
unchanged (two instances, one provider each, the `DNSEndpoint` → `cdn.cloudflare.net`
pointer trick) — what changes is identity, target discovery, network path, and how
aggressively you can trust the automation. Seven concrete differences:

### 1. AWS credentials: Pod Identity (or IRSA), never a static access key

Steps 2–3 create a static IAM user purely because a laptop-attached home cluster has
no way to assume an AWS role. That's homelab-only — never carry a long-lived access
key into a real cluster. On EKS, use **EKS Pod Identity** (AWS's current default
recommendation for new workloads as of 2026) or **IRSA** (still required if
`external-dns-aws` will ever run on Fargate, which doesn't support Pod Identity).

Pod Identity path:

```bash
# once per cluster — installs the Pod Identity Agent add-on
eksctl create addon --cluster <cluster-name> --name eks-pod-identity-agent

# IAM role with the same policy document as step 2 (or a prod-scoped copy of it,
# pointed at the real production hosted zone ARN)
aws iam create-role --role-name external-dns-aws-eks \
  --assume-role-policy-document file://pod-identity-trust-policy.json
aws iam attach-role-policy --role-name external-dns-aws-eks \
  --policy-arn arn:aws:iam::<ACCOUNT_ID>:policy/external-dns-prod-r53

eksctl create podidentityassociation \
  --cluster <cluster-name> \
  --namespace external-dns \
  --service-account-name external-dns-aws \
  --role-arn arn:aws:iam::<ACCOUNT_ID>:role/external-dns-aws-eks
```

`pod-identity-trust-policy.json`:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "pods.eks.amazonaws.com"},
    "Action": ["sts:AssumeRole", "sts:TagSession"]
  }]
}
```

No ServiceAccount annotation, no per-cluster OIDC trust policy to maintain — the
association itself binds `external-dns-aws`'s ServiceAccount to the role.

IRSA path (Fargate, or a cluster that predates Pod Identity): annotate the
ServiceAccount instead —

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-dns-aws
  namespace: external-dns
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::<ACCOUNT_ID>:role/external-dns-aws-eks
```

with the IAM role's trust policy federated to the cluster's OIDC provider and
condition-scoped to `system:serviceaccount:external-dns:external-dns-aws`, instead of
the `pods.eks.amazonaws.com` principal above. Either mechanism replaces the
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` env vars and the
`aws-route53-credentials` Secret from steps 3 and 7 entirely — remove both once the
role is wired up. Pod Identity and IRSA can run side by side in the same cluster if
you're migrating other workloads gradually; nothing here forces an all-or-nothing
switch.

### 2. Ingress target discovery: AWS Load Balancer Controller, no `--publish-status-address` hack

Step 6's `ingress-nginx` + `--publish-status-address` combo in the Cloudflare-only doc
exists solely because the home cluster has no cloud load balancer to populate
`Ingress.status.loadBalancer`. On EKS with the **AWS Load Balancer Controller**
installed, an Ingress like:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: dualdns-demo
  namespace: external-dns
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    external-dns.alpha.kubernetes.io/cloudflare-proxied: "true"
spec:
  ingressClassName: alb
  rules:
    - host: dualdns-demo.kwiatriot.com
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

gets its `status.loadBalancer.ingress[].hostname` populated automatically with the
real ALB DNS name once the controller provisions it — exactly what
`external-dns-cloudflare`'s `ingress` source expects, with zero extra flags.

That `.hostname` vs `.ip` distinction also changes the Cloudflare record **type**,
automatically: the `ingress` source writes an `A`/`AAAA` record when the status entry
is an IP, and a `CNAME` when it's a hostname. On this home cluster you've been
getting `A` records pointed at `10.0.31.54` purely because `ingress-nginx` publishes
a raw node IP; on EKS, the same `external-dns-cloudflare` Deployment — no flag
changes — will instead write `CNAME` records pointing at the ALB's DNS name, which is
also the correct target shape for an ELB/ALB (their IPs aren't stable, so pointing at
the DNS name rather than an IP is required, not optional). Step 9a demonstrates this
exact switch on the home cluster by faking an ALB-shaped hostname through
`--publish-status-address`, without needing EKS to see it happen.

### 3. Network path to the Route53 and Cloudflare APIs

The home cluster reaches both APIs over an unrestricted home internet connection.
EKS worker nodes/pods usually don't have that by default, especially in private
subnets:

- **Route53** — as of a November 2025 launch, Route53's API now supports a
  PrivateLink interface VPC endpoint, so `external-dns-aws` can reach it without a
  NAT Gateway if that endpoint is provisioned in the cluster's VPC. If it isn't (most
  existing clusters), the traditional path — a NAT Gateway for pods in private
  subnets — still works and is what most existing EKS setups use today.
- **Cloudflare** — the API (`api.cloudflare.com`) is a public internet endpoint with
  no AWS PrivateLink equivalent. `external-dns-cloudflare` needs outbound internet
  access (NAT Gateway, or a public subnet) regardless of what you do for Route53.
- If the cluster has restrictive `NetworkPolicy`/egress-firewall rules (Kubernetes
  NetworkPolicy, AWS Network Firewall, or a service mesh's egress controls), both
  Deployments need explicit egress allow-rules for `route53.amazonaws.com` (or the
  PrivateLink endpoint's private IPs) and `api.cloudflare.com` respectively —
  something this home cluster's flat network never surfaces as an issue.

### 4. `cloudflare-proxied: "true"` becomes usable at all

Step 9's demo runs with `cloudflare-proxied: "false"` out of necessity, not just
caution — Cloudflare's API flatly rejects creating a proxied record against a private
LAN target (`error 9003: Target <ip> is not allowed for a proxied record`), so
`external-dns-cloudflare` can't even create the record with `"true"` set on this
cluster, let alone prove traffic flows. On EKS, the ALB is a real internet-facing
origin, so the same annotation on the same Ingress shape both succeeds at record
creation *and* gives you a genuinely working, WAF-protected, proxied path — that gap
is the one thing this homelab exercise structurally can't validate, and it's worth
one real end-to-end request test against the ALB before calling the EKS rollout done.

### 5. Policy and hostname scoping get less conservative, deliberately

This doc defaults to `--policy=upsert-only`, a scoped IAM ARN, distinct test-only TXT
owner IDs, and an obviously-fake hostname specifically because it's pointed at the
production Route53/Cloudflare zones from an untrusted home cluster (see
[Safety / blast radius](#safety--blast-radius)). On EKS those same production zones
*are* the intended target, so once the pattern is validated:
  - Switch to `--policy=sync` on both instances so decommissioned
    Ingresses/DNSEndpoints clean up their records automatically — the thing
    `upsert-only` deliberately prevents here.
  - Pick permanent `--txt-owner-id` values for the real cluster (e.g.
    `eks-prod-cf` / `eks-prod-aws-r53`) rather than the `beatslab-k8s-*` ones used in
    this doc, and don't reuse the homelab's owner IDs — a shared owner ID between a
    disposable test cluster and production is exactly the TXT-registry conflict the
    registry is designed to prevent.
  - Drop the `dualdns-demo.*` hostname convention; real Ingresses use their real
    hosts.

### 6. Cloudflare token via a secrets manager, not a one-off `kubectl create secret`

Step 6's `kubectl create secret ... --from-literal` is fine for a throwaway homelab
token. AWS has no IRSA-style native mechanism for a third-party API token like
Cloudflare's, so on EKS store it in **AWS Secrets Manager** or **SSM Parameter
Store** and sync it into the cluster with the **External Secrets Operator** (which
itself can use Pod Identity/IRSA to read the secret) rather than a token pasted
straight into `kubectl`. This also gets you rotation and an audit trail the raw
Secret doesn't.

### 7. Multi-tenant scoping and observability

A shared production EKS cluster likely runs Ingresses from many teams, not just the
one demo app in step 9. Two things worth adding that don't matter on a single-purpose
home cluster:
  - Restrict what either instance picks up — `--annotation-filter` (e.g. only
    Ingresses labeled for `kwiatriot.com` automation) or splitting ExternalDNS by
    `--namespace`/`--ingress-class` — so an unrelated team's Ingress can't
    accidentally acquire a production record on this domain.
  - Both instances expose Prometheus metrics (`--metrics-address`, default `:7979`);
    scrape them and alert on reconciliation errors (`external_dns_registry_errors_total`
    and similar) — on the homelab a failed reconcile just means a demo record didn't
    appear, on production it means a real hostname silently stopped tracking its
    backend.
