# CKA Homelab: Deployments, Scheduling, and Resource Limits Practice

Runbook for the "rolling updates + multi-container pods + scheduling
constraints + resource limits" corner of the CKA syllabus, run against the
3 control-plane / 4 worker cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md) (`k8s-worker-1` through
`k8s-worker-4`). Everything here is `kubectl`-only — no SSH to nodes
required — so run it from your workstation kubeconfig or from
`k8s-server-1`.

```bash
kubectl get nodes   # sanity check before starting — expect 7 nodes Ready
```

## Checklist

- [ ] Create a Deployment with `maxSurge=2`, `maxUnavailable=0`, `minReadySeconds=10`
- [ ] Trigger a rolling update, pause mid-rollout, inspect state, resume
- [ ] Roll back to a specific revision: `kubectl rollout undo deployment/myapp --to-revision=2`
- [ ] Write a pod with an init container that writes a file, consumed by the main container
- [ ] Write a sidecar pod: nginx serving content + a sidecar writing to a shared `emptyDir` volume
- [ ] Create a PriorityClass and assign it to a deployment
- [ ] Deploy a pod with `requiredDuringScheduling` node affinity — verify it lands on the right node, then remove the label and watch it become unschedulable
- [ ] Use pod anti-affinity to spread replicas across nodes: `topologyKey: kubernetes.io/hostname`
- [ ] Taint a worker node, deploy with and without matching toleration, observe behavior
- [ ] Set CPU limit lower than request — observe throttling in `kubectl top pod`

---

## 0. Namespace + metrics-server prerequisite

```bash
kubectl create namespace sched-demo
```

The last checklist item needs `kubectl top pod`, which needs metrics-server.
Install it now so it has time to warm up:

```bash
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml

# kubeadm homelab clusters use self-signed kubelet serving certs, which
# metrics-server rejects by default — patch in the insecure-TLS flag
kubectl -n kube-system patch deployment metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

kubectl -n kube-system rollout status deployment/metrics-server
kubectl top nodes   # confirm it's actually returning data before moving on
```

## 1. Deployment — `maxSurge=2`, `maxUnavailable=0`, `minReadySeconds=10`

```yaml
# myapp-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: myapp
  namespace: sched-demo
spec:
  replicas: 4
  minReadySeconds: 10
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 2
      maxUnavailable: 0
  selector:
    matchLabels:
      app: myapp
  template:
    metadata:
      labels:
        app: myapp
    spec:
      containers:
        - name: myapp
          image: nginx:1.25
          ports:
            - containerPort: 80
          readinessProbe:
            httpGet:
              path: /
              port: 80
            initialDelaySeconds: 2
            periodSeconds: 3
```

```bash
kubectl apply -f myapp-deployment.yaml
kubectl annotate deployment/myapp kubernetes.io/change-cause="initial rollout nginx:1.25" -n sched-demo
kubectl rollout status deployment/myapp -n sched-demo
kubectl get rs -n sched-demo -o wide
```

`maxUnavailable: 0` means the Deployment never drops below 4 *available*
pods; `maxSurge: 2` means it can run up to 6 total while the new
ReplicaSet ramps up. The `readinessProbe` plus `minReadySeconds: 10`
matters for step 2 — without them, pods flip to Ready instantly and the
rollout finishes before there's anything to pause and inspect.

## 2. Trigger a rolling update, pause mid-rollout, inspect, resume

```bash
kubectl set image deployment/myapp myapp=nginx:1.27 -n sched-demo
kubectl annotate deployment/myapp kubernetes.io/change-cause="bump to nginx:1.27" -n sched-demo
kubectl rollout pause deployment/myapp -n sched-demo
```

Run `pause` immediately after `set image` — the controller starts
creating the new ReplicaSet as soon as the spec change lands, and
`minReadySeconds: 10` is the only thing buying you a window to catch it
mid-flight.

Inspect the paused state:

```bash
kubectl get rs -n sched-demo -o wide            # old + new RS both present, both with replicas > 0
kubectl get pods -n sched-demo -o wide --show-labels
kubectl describe deployment myapp -n sched-demo | grep -A6 Conditions
```

`kubectl rollout status` on a paused Deployment exits immediately with
`error: deployment "myapp" is paused` rather than blocking — that's
expected, not a stuck rollout.

Resume and confirm it completes:

```bash
kubectl rollout resume deployment/myapp -n sched-demo
kubectl rollout status deployment/myapp -n sched-demo
```

## 3. Roll back to a specific revision

```bash
kubectl rollout history deployment/myapp -n sched-demo
kubectl rollout history deployment/myapp -n sched-demo --revision=2
kubectl rollout undo deployment/myapp --to-revision=2 -n sched-demo
kubectl rollout status deployment/myapp -n sched-demo
kubectl rollout history deployment/myapp -n sched-demo
```

Revision 1 is the initial `nginx:1.25` apply, revision 2 is the
`nginx:1.27` image bump from step 2 — both have a `CHANGE-CAUSE` in the
history table because of the `kubernetes.io/change-cause` annotations set
above (`--record` was removed from `kubectl`, so this annotation is now
the only way to populate that column).

## 4. Init container writes a file, consumed by the main container

```yaml
# init-container-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  name: init-demo
  namespace: sched-demo
spec:
  initContainers:
    - name: init-writer
      image: busybox:1.36
      command: ["sh", "-c", "echo 'hello from init container' > /work/data.txt"]
      volumeMounts:
        - name: shared-data
          mountPath: /work
  containers:
    - name: main
      image: busybox:1.36
      command: ["sh", "-c", "cat /work/data.txt && sleep 3600"]
      volumeMounts:
        - name: shared-data
          mountPath: /work
  volumes:
    - name: shared-data
      emptyDir: {}
```

```bash
kubectl apply -f init-container-demo.yaml
kubectl get pod init-demo -n sched-demo -w   # Init:0/1 -> PodInitializing -> Running
kubectl logs init-demo -n sched-demo -c init-writer
kubectl logs init-demo -n sched-demo -c main   # prints "hello from init container"
```

## 5. Sidecar pod — nginx + sidecar writing to shared `emptyDir`

Cluster is on v1.34/v1.35, so native sidecars (GA since 1.29) are
available: an `initContainers` entry with `restartPolicy: Always` starts
before the main container, keeps running for the pod's whole lifetime, and
is torn down after the main container on termination — a better fit here
than a second entry under `containers:`.

```yaml
# sidecar-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  name: sidecar-demo
  namespace: sched-demo
spec:
  initContainers:
    - name: content-writer
      image: busybox:1.36
      restartPolicy: Always   # marks this as a native sidecar, not a one-shot init container
      command:
        - sh
        - -c
        - |
          while true; do
            echo "<html><body>updated at $(date -Iseconds)</body></html>" > /usr/share/nginx/html/index.html
            sleep 5
          done
      volumeMounts:
        - name: html
          mountPath: /usr/share/nginx/html
      readinessProbe:
        exec:
          command: ["test", "-f", "/usr/share/nginx/html/index.html"]
  containers:
    - name: nginx
      image: nginx:1.25
      ports:
        - containerPort: 80
      volumeMounts:
        - name: html
          mountPath: /usr/share/nginx/html
          readOnly: true
  volumes:
    - name: html
      emptyDir: {}
```

```bash
kubectl apply -f sidecar-demo.yaml
kubectl get pod sidecar-demo -n sched-demo   # READY 2/2 once the sidecar's readinessProbe passes
kubectl exec sidecar-demo -n sched-demo -c nginx -- curl -s localhost
kubectl logs sidecar-demo -n sched-demo -c content-writer
```

## 6. PriorityClass assigned to a deployment

```yaml
# high-priority-class.yaml
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: high-priority
value: 1000000
globalDefault: false
description: "Reserved for latency-sensitive workloads in sched-demo practice"
```

```yaml
# priority-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: priority-app
  namespace: sched-demo
spec:
  replicas: 2
  selector:
    matchLabels:
      app: priority-app
  template:
    metadata:
      labels:
        app: priority-app
    spec:
      priorityClassName: high-priority
      containers:
        - name: priority-app
          image: nginx:1.25
```

```bash
kubectl apply -f high-priority-class.yaml
kubectl apply -f priority-deployment.yaml
kubectl get pods -n sched-demo -l app=priority-app \
  -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,CLASS:.spec.priorityClassName
```

Not forcing an actual preemption scenario here (would mean starving a
shared homelab node on purpose) — this just confirms the priority value
is attached to the pod spec, which is what the exam objective tests.

## 7. Node affinity — `requiredDuringSchedulingIgnoredDuringExecution`

```bash
kubectl label node k8s-worker-1 disktype=ssd
```

```yaml
# affinity-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  name: affinity-demo
  namespace: sched-demo
spec:
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: disktype
                operator: In
                values:
                  - ssd
  containers:
    - name: affinity-demo
      image: nginx:1.25
```

```bash
kubectl apply -f affinity-demo.yaml
kubectl get pod affinity-demo -n sched-demo -o wide   # NODE column == k8s-worker-1
```

Now remove the label and watch it become unschedulable. The
`IgnoredDuringExecution` suffix means a pod **already running** is not
evicted when the label disappears — so delete and recreate to see the
scheduling effect, not just remove the label and stare at the same pod:

```bash
kubectl label node k8s-worker-1 disktype-
kubectl delete pod affinity-demo -n sched-demo
kubectl apply -f affinity-demo.yaml
kubectl get pod affinity-demo -n sched-demo -w   # stays Pending
kubectl describe pod affinity-demo -n sched-demo
# Events: 0/7 nodes are available: 3 node(s) had untolerated taint
# {node-role.kubernetes.io/control-plane: }, 4 node(s) didn't match
# Pod's node affinity/selector.
```

## 8. Pod anti-affinity — spread replicas by `kubernetes.io/hostname`

```yaml
# anti-affinity-deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: spread-app
  namespace: sched-demo
spec:
  replicas: 4
  selector:
    matchLabels:
      app: spread-app
  template:
    metadata:
      labels:
        app: spread-app
    spec:
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchLabels:
                  app: spread-app
              topologyKey: kubernetes.io/hostname
      containers:
        - name: spread-app
          image: nginx:1.25
```

```bash
kubectl apply -f anti-affinity-deployment.yaml
kubectl get pods -n sched-demo -l app=spread-app -o wide   # 4 pods, 4 distinct worker nodes
```

Prove the constraint is real by asking for a 5th replica — there are only
4 workers, so it has nowhere to go:

```bash
kubectl scale deployment/spread-app -n sched-demo --replicas=5
kubectl get pods -n sched-demo -l app=spread-app -o wide   # 5th pod Pending
kubectl describe pod <pending-pod-name> -n sched-demo      # didn't satisfy existing pod's anti-affinity rules
kubectl scale deployment/spread-app -n sched-demo --replicas=4   # scale back down
```

## 9. Taint a node, deploy with and without a matching toleration

```bash
kubectl taint node k8s-worker-4 dedicated=gpu:NoSchedule
kubectl describe node k8s-worker-4 | grep Taints
```

Pin both test pods to `k8s-worker-4` with `nodeSelector` so the taint's
effect (or lack of it) is unambiguous rather than the scheduler quietly
placing the pod elsewhere.

```yaml
# no-toleration-pod.yaml
apiVersion: v1
kind: Pod
metadata:
  name: no-toleration
  namespace: sched-demo
spec:
  nodeSelector:
    kubernetes.io/hostname: k8s-worker-4
  containers:
    - name: no-toleration
      image: nginx:1.25
```

```bash
kubectl apply -f no-toleration-pod.yaml
kubectl get pod no-toleration -n sched-demo         # Pending
kubectl describe pod no-toleration -n sched-demo    # Events: node(s) had untolerated taint {dedicated: gpu}
```

```yaml
# with-toleration-pod.yaml
apiVersion: v1
kind: Pod
metadata:
  name: with-toleration
  namespace: sched-demo
spec:
  nodeSelector:
    kubernetes.io/hostname: k8s-worker-4
  tolerations:
    - key: dedicated
      operator: Equal
      value: gpu
      effect: NoSchedule
  containers:
    - name: with-toleration
      image: nginx:1.25
```

```bash
kubectl apply -f with-toleration-pod.yaml
kubectl get pod with-toleration -n sched-demo -o wide   # Running on k8s-worker-4
```

Remove the taint once done:

```bash
kubectl taint node k8s-worker-4 dedicated=gpu:NoSchedule-
```

## 10. CPU limit lower than request — and actual throttling

**First, the literal ask.** Kubernetes validates `limits.cpu >=
requests.cpu` at admission — setting the limit lower than the request
doesn't produce a throttled pod, it produces a rejected one:

```yaml
# invalid-limit.yaml
apiVersion: v1
kind: Pod
metadata:
  name: invalid-limit
  namespace: sched-demo
spec:
  containers:
    - name: invalid-limit
      image: nginx:1.25
      resources:
        requests:
          cpu: "500m"
        limits:
          cpu: "100m"
```

```bash
kubectl apply -f invalid-limit.yaml
# Error from server (Forbidden): error when creating "invalid-limit.yaml":
# Pod "invalid-limit" is invalid: spec.containers[0].resources.limits[cpu]:
# must be greater than or equal to cpu request
```

**What actually produces throttling** is a limit set below what the
container *wants* to use, with `requests == limits` (a valid, common
pattern):

```yaml
# throttle-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  name: throttle-demo
  namespace: sched-demo
spec:
  containers:
    - name: burner
      image: busybox:1.36
      command: ["sh", "-c", "while true; do :; done"]   # tries to burn a full core
      resources:
        requests:
          cpu: "50m"
        limits:
          cpu: "50m"
```

```bash
kubectl apply -f throttle-demo.yaml
sleep 30
kubectl top pod throttle-demo -n sched-demo
# CPU column plateaus around 50m even though the loop wants 1000m — that
# ceiling is the CFS quota enforcing the limit, i.e. throttling.
```

`kubectl top` only shows usage, not throttling events. For the actual CFS
throttle counters, read the container's cgroup stats directly:

```bash
kubectl exec throttle-demo -n sched-demo -- sh -c \
  'cat /sys/fs/cgroup/cpu.stat 2>/dev/null || cat /sys/fs/cgroup/cpu/cpu.stat'
# nr_throttled / throttled_time climbing over repeated reads confirms it
```

---

## Cleanup

```bash
kubectl delete namespace sched-demo
kubectl delete priorityclass high-priority
kubectl label node k8s-worker-1 disktype- --ignore-not-found
kubectl taint node k8s-worker-4 dedicated=gpu:NoSchedule-

# optional — only if you don't want metrics-server running permanently
kubectl delete -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

## Troubleshooting notes specific to this environment

- **`kubectl rollout status` seems to hang after `pause`:** it doesn't —
  on a paused Deployment it returns immediately with `error: deployment
  "myapp" is paused`. A real hang means the rollout controller is stuck,
  which is a different problem.
- **`kubectl rollout undo --to-revision=2` and then `rollout history`
  shows a new, higher revision number, not "2":** rollback creates a
  fresh revision that *reuses revision 2's pod template*; it never
  resurrects the old revision number. Confirm the template matches with
  `kubectl rollout history --revision=<new-number>`, not by looking for
  the number 2 to reappear.
- **`--record` doesn't exist:** it was removed from `kubectl`. Use
  `kubectl annotate deployment/<name> kubernetes.io/change-cause="..."`
  after each change if you want the `CHANGE-CAUSE` column populated in
  `rollout history`.
- **Removing a node label doesn't unschedule the pod already running
  there:** `requiredDuringSchedulingIgnoredDuringExecution` only
  evaluates at scheduling time. To see the "unschedulable" half of this
  exercise you must delete and recreate the pod after removing the label.
- **Native sidecar syntax (`initContainers` + `restartPolicy: Always`)
  needs Kubernetes 1.29+.** This cluster runs v1.34/v1.35 per
  [kubeadm-cluster-upgrade.md](kubeadm-cluster-upgrade.md), so it's safe
  here, but the same YAML on an older cluster is silently treated as a
  normal one-shot init container that blocks the pod from starting nginx.
- **CPU `limit < request` fails at admission, not at runtime:** if the
  goal is to *observe throttling*, don't chase a lower limit than
  request — set `requests == limits` below the workload's actual CPU
  appetite instead (see step 10).
- **`kubectl top pod` returns `error: Metrics API not available` right
  after `kubectl apply`:** metrics-server needs a scrape cycle (default
  ~15–60s) before data exists for a brand-new pod; also confirm the
  `--kubelet-insecure-tls` patch from step 0 actually landed
  (`kubectl -n kube-system get deployment metrics-server -o yaml | grep
  insecure-tls`) — without it, metrics-server can't reach kubelets in a
  kubeadm cluster using self-signed serving certs.
- **`kubectl label node ... disktype-` / `kubectl taint node ...
  dedicated=gpu:NoSchedule-` print a "not found" warning on cleanup if
  already removed:** harmless, just means an earlier cleanup step already
  ran.
