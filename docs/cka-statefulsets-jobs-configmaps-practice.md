# CKA Homelab: StatefulSets, Jobs, ConfigMaps & Secrets Practice

Runbook for the "StatefulSets + Jobs/CronJobs + ConfigMap/Secret/Downward API"
corner of the CKA syllabus (Week 6, Wed 7/29 – Thu 7/30), run against the 3
control-plane / 4 worker cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md). Everything here is
`kubectl`-only — no SSH to nodes required — so run it from your workstation
kubeconfig or from `k8s-server-1`.

```bash
kubectl get nodes   # sanity check before starting — expect 7 nodes Ready
```

## Checklist

- [ ] Deploy a StatefulSet with `volumeClaimTemplates` (use a local StorageClass or hostpath provisioner)
- [ ] Scale up/down and observe ordering: `kubectl get pods -w`
- [ ] Delete a StatefulSet pod — observe it recreate with the same name and PVC
- [ ] Create a parallel Job with `completions: 5`, `parallelism: 2` — watch pods run in batches
- [ ] Create a CronJob, suspend it, manually trigger a job from it: `kubectl create job manual --from=cronjob/mycron`
- [ ] Mount a ConfigMap as a volume and as individual env vars in the same pod
- [ ] Create a TLS secret from cert files: `kubectl create secret tls mytls --cert=tls.crt --key=tls.key`
- [ ] Use a projected volume combining a Secret and ConfigMap into one mount path
- [ ] Use the Downward API to inject pod name and namespace as env vars

---

## 0. Namespace + StorageClass prerequisite

```bash
kubectl create namespace workload-demo
```

No default StorageClass exists on this cluster yet — item 1 needs one.
Install Rancher's `local-path-provisioner`, the lightest option for a
kubeadm homelab backed by local node disks:

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml
kubectl -n local-path-storage rollout status deployment/local-path-provisioner
kubectl get storageclass   # confirm "local-path" shows up
kubectl patch storageclass local-path -p '{"metadata": {"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
```

`local-path-provisioner` binds a PVC to whichever node the consuming pod
first lands on (`volumeBindingMode: WaitForFirstConsumer`) — fine for this
exercise, but a reminder for the real exam not to assume ReadWriteMany or
cross-node volume portability from it.

## 1. StatefulSet with `volumeClaimTemplates`

```yaml
# web-statefulset.yaml
apiVersion: v1
kind: Service
metadata:
  name: web
  namespace: workload-demo
  labels:
    app: web
spec:
  clusterIP: None   # headless — required for StatefulSet stable network IDs
  selector:
    app: web
  ports:
    - port: 80
      name: http
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: web
  namespace: workload-demo
spec:
  serviceName: web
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
              name: http
          volumeMounts:
            - name: data
              mountPath: /usr/share/nginx/html
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: local-path
        resources:
          requests:
            storage: 1Gi
```

```bash
kubectl apply -f web-statefulset.yaml
kubectl get pods -n workload-demo -l app=web -w   # web-0 Running before web-1 starts creating
kubectl get pvc -n workload-demo   # one PVC per pod: data-web-0, data-web-1, data-web-2
kubectl get pod web-0 -n workload-demo -o jsonpath='{.spec.hostname}.{.spec.subdomain}'; echo
# -> web-0.web — stable DNS name, resolves inside the cluster to this pod specifically
```

## 2. Scale up/down — ordered

```bash
kubectl scale statefulset/web -n workload-demo --replicas=5
kubectl get pods -n workload-demo -l app=web -w
# web-3 reaches Running before web-4 is even created — ordered scale-up

kubectl scale statefulset/web -n workload-demo --replicas=2
kubectl get pods -n workload-demo -l app=web -w
# web-4 terminates first, then web-3 — reverse-ordinal scale-down
```

## 3. Delete a StatefulSet pod — recreated with same name + PVC

```bash
kubectl get pod web-0 -n workload-demo -o jsonpath='{.metadata.uid}'; echo
kubectl delete pod web-0 -n workload-demo
kubectl get pods -n workload-demo -l app=web -w   # web-0 reappears, same name
kubectl get pod web-0 -n workload-demo -o jsonpath='{.metadata.uid}'; echo   # different UID, same name
kubectl get pvc data-web-0 -n workload-demo   # never deleted, reattached to the new web-0
```

The name and the PVC binding are what "identity" means for a StatefulSet —
the underlying pod object is still disposable and gets a new UID like any
other pod.

## 4. Parallel Job — `completions: 5`, `parallelism: 2`

```yaml
# parallel-job.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: parallel-demo
  namespace: workload-demo
spec:
  completions: 5
  parallelism: 2
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:1.36
          command: ["sh", "-c", "echo starting; sleep 10; echo done"]
```

```bash
kubectl apply -f parallel-job.yaml
kubectl get pods -n workload-demo -l job-name=parallel-demo -w
# never more than 2 Running at once; 5 total complete across ~3 batches
kubectl get job parallel-demo -n workload-demo -w   # COMPLETIONS climbs 0/5 -> 5/5
```

## 5. CronJob — suspend, manual trigger

```yaml
# backup-cronjob.yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: mycron
  namespace: workload-demo
spec:
  schedule: "*/5 * * * *"
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          containers:
            - name: backup
              image: busybox:1.36
              command: ["sh", "-c", "echo backup ran at $(date)"]
```

```bash
kubectl apply -f backup-cronjob.yaml
kubectl patch cronjob mycron -n workload-demo -p '{"spec":{"suspend":true}}'
kubectl get cronjob mycron -n workload-demo   # SUSPEND column: True — schedule no longer fires

kubectl create job manual --from=cronjob/mycron -n workload-demo
kubectl get pods -n workload-demo -l job-name=manual
kubectl logs -n workload-demo -l job-name=manual   # "backup ran at ..."
```

`create job --from=cronjob/...` runs the CronJob's pod template exactly
once, immediately — it works the same whether the CronJob is suspended or
not, which is the whole point of using it to test a schedule without
waiting on cron.

## 6. ConfigMap — volume mount and env vars, same pod

```yaml
# app-config.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: app-config
  namespace: workload-demo
data:
  APP_MODE: "practice"
  APP_REGION: "homelab"
  app.properties: |
    log.level=debug
    feature.flag=true
```

```yaml
# configmap-consumer.yaml
apiVersion: v1
kind: Pod
metadata:
  name: configmap-consumer
  namespace: workload-demo
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "env | grep APP_; cat /etc/config/app.properties; sleep 3600"]
      envFrom:
        - configMapRef:
            name: app-config
      volumeMounts:
        - name: config-volume
          mountPath: /etc/config
  volumes:
    - name: config-volume
      configMap:
        name: app-config
```

```bash
kubectl apply -f app-config.yaml
kubectl apply -f configmap-consumer.yaml
kubectl logs configmap-consumer -n workload-demo
# APP_MODE=practice / APP_REGION=homelab from envFrom, then the app.properties
# contents from the volume mount
```

`envFrom.configMapRef` pulls every key as an env var, which is why
`app.properties` (a multi-line value with a `.` in the key — not a valid env
var name) has to come in through the volume mount instead. Mixing both
consumption styles on the same ConfigMap in one pod is exactly what this
task tests.

## 7. TLS secret from cert files

```bash
openssl req -x509 -newkey rsa:2048 -keyout /tmp/tls.key -out /tmp/tls.crt \
  -days 1 -nodes -subj "/CN=mytls.practice.local"

kubectl create secret tls mytls --cert=/tmp/tls.crt --key=/tmp/tls.key -n workload-demo
kubectl get secret mytls -n workload-demo -o jsonpath='{.type}'; echo   # kubernetes.io/tls
kubectl get secret mytls -n workload-demo -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject
rm /tmp/tls.key /tmp/tls.crt
```

## 8. Projected volume — Secret + ConfigMap in one mount

```yaml
# projected-consumer.yaml
apiVersion: v1
kind: Pod
metadata:
  name: projected-consumer
  namespace: workload-demo
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "ls -l /etc/combined; cat /etc/combined/APP_MODE; echo; cat /etc/combined/tls.crt | head -1; sleep 3600"]
      volumeMounts:
        - name: combined
          mountPath: /etc/combined
          readOnly: true
  volumes:
    - name: combined
      projected:
        sources:
          - configMap:
              name: app-config
              items:
                - key: APP_MODE
                  path: APP_MODE
          - secret:
              name: mytls
              items:
                - key: tls.crt
                  path: tls.crt
```

```bash
kubectl apply -f projected-consumer.yaml
kubectl logs projected-consumer -n workload-demo
# APP_MODE and tls.crt both listed under /etc/combined, sourced from two
# different API objects mounted at one path
```

## 9. Downward API — pod name and namespace as env vars

```yaml
# downward-consumer.yaml
apiVersion: v1
kind: Pod
metadata:
  name: downward-consumer
  namespace: workload-demo
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "echo POD_NAME=$POD_NAME; echo POD_NAMESPACE=$POD_NAMESPACE; sleep 3600"]
      env:
        - name: POD_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
```

```bash
kubectl apply -f downward-consumer.yaml
kubectl logs downward-consumer -n workload-demo
# POD_NAME=downward-consumer
# POD_NAMESPACE=workload-demo
```

`fieldRef` only covers metadata known before the container starts (name,
namespace, labels, UID, node/pod IPs). Anything computed at runtime — like
actual resource **usage** rather than the configured request/limit — needs
`resourceFieldRef` instead, not `fieldRef`.

---

## Cleanup

```bash
kubectl delete namespace workload-demo

# optional — only if no later CKA week needs a StorageClass in the homelab
kubectl delete -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml
```

## Troubleshooting notes specific to this environment

- **StatefulSet PVCs stuck `Pending` right after `apply`:** expected —
  `local-path`'s `volumeBindingMode: WaitForFirstConsumer` delays binding
  until the pod that will use the PVC is actually scheduled. It resolves
  itself within a few seconds; if it doesn't, check `kubectl -n
  local-path-storage get pods` for a crashed provisioner.
- **`envFrom` silently drops `app.properties` from the env var list:**
  keys that aren't valid environment variable names (contains a `.`) are
  skipped by the kubelet, with a warning event
  (`kubectl describe pod configmap-consumer -n workload-demo`, look for
  `InvalidVariableNames`) rather than a hard failure. That's *why* this
  task needs the volume mount for that key, not a bug to chase.
- **`kubectl create job manual --from=cronjob/mycron` fails with "not
  found":** the flag takes `cronjob/<name>`, not just `<name>` — and it
  still needs the CronJob object to exist, `suspend: true` only stops the
  *schedule* from firing, it doesn't remove the object.
- **`kubectl get secret ... -o jsonpath='{.data.tls\.crt}'` returns
  nothing without the backslash:** jsonpath treats `.` as a field
  separator, so a literal dot in a key name (`tls.crt`) must be escaped as
  `tls\.crt` or the whole expression fails to match.
- **Scale-down step 2 shows all pods disappear "at once" if you weren't
  watching fast enough:** `-w` on a 4-node homelab with fast-terminating
  nginx pods can blow past the ordering window in under a second — rerun
  with `kubectl get pods -n workload-demo -l app=web
  --watch-only=false -o wide` right after issuing the scale command if you
  miss it, or read pod `deletionTimestamp` values after the fact instead
  of trusting eyeballed `-w` output.
- **Self-signed cert from step 7 expiring:** `-days 1` is intentional —
  this is throwaway practice material, not something to reuse past this
  session.
