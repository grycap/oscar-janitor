#!/bin/bash
# =============================================================
# generate-garbage.sh — Generates "garbage" resources in OSCAR
# to test that cleanup policies are working.
#
# Generates garbage in the real services namespace (oscar-svc) and other
# additional test namespaces, to be able to test
# oscar-janitor.sh --all-user-namespaces.
#
# Usage:
#   ./generate-garbage.sh           # generates everything, in all namespaces
#   ./generate-garbage.sh jobs      # only Jobs
#   ./generate-garbage.sh pvcs      # only PVCs
#   ./generate-garbage.sh configmaps # only orphaned ConfigMaps
#   ./generate-garbage.sh deploy    # only orphaned Deployment/Service (+ discovery label)
#   ./generate-garbage.sh images    # only images
#   ./generate-garbage.sh services  # only the healthy control service (must NOT be reported)
#   ./generate-garbage.sh exposure  # only orphaned Ingress/HTTPRoute/IngressRoute/Middleware (+ their controls)
#   ./generate-garbage.sh knative   # OPT-IN, not part of "all": real Knative Services
#                                   # (degraded service, revision rollover, traffic split)
#   ./generate-garbage.sh clean     # deletes the generated resources (namespaces are kept)
#   ./generate-garbage.sh clean-ns  # deletes resources AND removes the test namespaces
# =============================================================
NS_BASE="oscar-svc"
# Additional test namespaces, to simulate a multi-tenant OSCAR deployment
# and be able to test --all-user-namespaces. Edit this list if you
# want more/less namespaces or different names.
EXTRA_NAMESPACES=("oscar-svc-team-a" "oscar-svc-team-b")
NAMESPACES=("$NS_BASE" "${EXTRA_NAMESPACES[@]}")

LABEL="oscar-cleanup-test=true"
# StorageClass for the control PVC that must end up Bound (override with
# PVC_STORAGE_CLASS=<name> if your cluster has no "nfs" class).
PVC_STORAGE_CLASS="${PVC_STORAGE_CLASS:-nfs}"
TARGET="${1:-all}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  ✓ $1${NC}"; }
info() { echo -e "  · $1"; }
sep()  { echo ""; echo "━━━ $1 ━━━"; }

ensure_namespace() {
  local ns="$1"
  if kubectl get ns "$ns" >/dev/null 2>&1; then
    info "Namespace '$ns' already exists"
  else
    kubectl create ns "$ns" >/dev/null 2>&1 && ok "Namespace '$ns' created"
  fi
}

# ── CLEANUP of generated resources ────────────────────────────
if [ "$TARGET" == "clean" ] || [ "$TARGET" == "clean-ns" ]; then
  echo "Deleting test resources in: ${NAMESPACES[*]}..."
  for ns in "${NAMESPACES[@]}"; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    # Knative Services first: Knative would recreate the Deployments/Services
    # it owns while the ksvc still exists. Optional CRDs are only touched if
    # they are installed (kubectl aborts a whole "delete a,b,c" on an unknown kind).
    for res in services.serving.knative.dev httproutes.gateway.networking.k8s.io \
               middlewares.traefik.io middlewares.traefik.containo.us \
               ingressroutes.traefik.io ingressroutes.traefik.containo.us; do
      kubectl get crd "$res" >/dev/null 2>&1 && kubectl delete "$res" -n "$ns" -l $LABEL 2>/dev/null || true
    done
    kubectl delete ingress -n "$ns" -l $LABEL 2>/dev/null || true
    kubectl delete jobs,pods,pvc,configmap,deployment,service -n "$ns" -l $LABEL 2>/dev/null \
      && ok "Resources deleted in $ns" || true
  done
  docker exec oscar-control-plane \
    crictl rmi busybox:1.35 busybox:1.36 alpine:3.17 2>/dev/null \
    && ok "Test images deleted" || true
  if [ "$TARGET" == "clean-ns" ]; then
    for ns in "${EXTRA_NAMESPACES[@]}"; do
      kubectl delete ns "$ns" 2>/dev/null && ok "Test namespace '$ns' deleted" || true
    done
  fi
  echo ""
  echo "Cleanup of test resources completed."
  exit 0
fi

echo ""
echo "┌────────────────────────────────────────────┐"
echo "│  OSCAR — Garbage Generator for Testing  │"
echo "└────────────────────────────────────────────┘"
echo ""
echo "Target Namespaces: ${NAMESPACES[*]}"

# The test namespaces must exist before generating anything in them
# (oscar-svc is assumed to already exist, but ensure_namespace won't fail if it does)
for ns in "${NAMESPACES[@]}"; do
  ensure_namespace "$ns"
done

# ── 1. JOBS ───────────────────────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "jobs" ]; then
sep "1. Completed and failed Jobs"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# Job that completes correctly
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-completed-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'Job completed OK'; sleep 2"]
EOF
ok "Job completed #1 created ($ns)"
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-completed-2
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'Another job completed'; sleep 1"]
EOF
ok "Job completed #2 created ($ns)"
# Job that fails
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-failed-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'This job is going to fail'; exit 1"]
EOF
ok "Job failed #1 created ($ns)"
done
info "Waiting for jobs to complete (15s)..."
sleep 15
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get jobs -n "$ns" -l $LABEL
done
fi

# ── 2. PVCs ───────────────────────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "pvcs" ]; then
sep "2. PVCs without an associated Pod"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# PVC in Pending state (StorageClass doesn't exist — never bound)
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-pending-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nonexistent-storageclass
  resources:
    requests:
      storage: 1Gi
EOF
ok "PVC Pending #1 created ($ns, StorageClass doesn't exist)"
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-pending-2
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    oscar.upv.es/transient: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nonexistent-storageclass
  resources:
    requests:
      storage: 512Mi
EOF
ok "PVC Pending #2 created ($ns, marked as transient)"
# PVC created and mounted by a Job that has already completed (will remain orphaned)
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nfs
  resources:
    requests:
      storage: 100Mi
EOF
ok "Orphaned PVC #1 created ($ns, mounted by Job that has already completed)"
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-with-pvc
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: writer
          image: busybox:latest
          command: ["sh", "-c", "echo 'writing to PVC'; sleep 3; echo 'done'"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: garbage-pvc-orphan-1
EOF
ok "Job with PVC created ($ns, the PVC will remain orphaned when the Job completes)"
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get pvc -n "$ns" -l $LABEL
done
fi

# ── 3. ORPHANED CONFIGMAPS ───────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "configmaps" ]; then
sep "3. Orphaned ConfigMaps"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
for i in 1 2 3; do
kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: garbage-configmap-$i
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
data:
  function: "oscar-function-deleted-$i"
  date: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  state: "orphaned"
EOF
ok "Orphaned ConfigMap #$i created ($ns)"
done
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get configmap -n "$ns" -l $LABEL
done
fi

# ── 4. ORPHANED DEPLOYMENT/SERVICE (+ discovery label) ────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "deploy" ]; then
sep "4. Orphaned Deployment/Service"
info "This section also adds the label 'serving.knative.dev/service' (the"
info "label used by oscar-janitor.sh --all-user-namespaces to discover namespaces)"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# Deployment resembling a Knative "sync invocation" but WITHOUT an associated
# Service ConfigMap -> it should appear as an orphan in the deploy_svc check,
# and it enables --all-user-namespaces to discover this namespace.
kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: garbage-deploy-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-deploy-orphan-1
spec:
  replicas: 0
  selector:
    matchLabels:
      app: garbage-deploy-orphan-1
  template:
    metadata:
      labels:
        app: garbage-deploy-orphan-1
        oscar-cleanup-test: "true"
    spec:
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "sleep 3600"]
EOF
ok "Orphaned Deployment created ($ns, without associated Service ConfigMap)"
# Service without associated Deployment/endpoints
kubectl apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: garbage-svc-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  selector:
    app: no-pod-has-this-label
  ports:
    - port: 80
      targetPort: 8080
EOF
ok "Orphaned Service created ($ns, without endpoints)"
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get deploy,svc -n "$ns" -l $LABEL
done
fi

# ── 5. HEALTHY CONTROL SERVICE (negative control) ─────────────
# A healthy OSCAR-like service using Knative naming: base name
# "garbage-ok-svc", Deployment/Services with revision suffixes, all labeled
# serving.knative.dev/service, ConfigMap named after the base name, and a PVC
# mounted by the running Deployment. NOTHING here may appear in any
# oscar-janitor report, at any age. If something does, the association or
# mounted-PVC logic has a false positive.
make_ok_service() {
  local ns="$1"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: garbage-ok-svc
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
data:
  note: "control: healthy service, must NOT be reported"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-mounted
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $PVC_STORAGE_CLASS
  resources:
    requests:
      storage: 100Mi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: garbage-ok-svc-00001-deployment
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-ok-svc
spec:
  replicas: 1
  selector:
    matchLabels:
      app: garbage-ok-svc
  template:
    metadata:
      labels:
        app: garbage-ok-svc
        oscar-cleanup-test: "true"
    spec:
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "sleep 86400"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: garbage-pvc-mounted
---
apiVersion: v1
kind: Service
metadata:
  name: garbage-ok-svc
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-ok-svc
spec:
  selector:
    app: garbage-ok-svc
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: garbage-ok-svc-00001
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-ok-svc
spec:
  selector:
    app: garbage-ok-svc
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: garbage-ok-svc-00001-private
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-ok-svc
spec:
  selector:
    app: garbage-ok-svc
  ports:
    - port: 80
      targetPort: 8080
EOF
}

if [ "$TARGET" == "all" ] || [ "$TARGET" == "services" ]; then
sep "5. Healthy control service (must NOT be reported)"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
make_ok_service "$ns"
ok "Healthy service 'garbage-ok-svc' created ($ns): ConfigMap, Deployment ...-00001-deployment, 3 Services, mounted PVC"
done
info "Expected in oscar-janitor reports: NOTHING about garbage-ok-svc* or garbage-pvc-mounted"
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get deploy,svc,configmap,pvc -n "$ns" -l $LABEL | grep -i "ok-svc\|pvc-mounted" || true
done
fi

# ── 6. EXPOSURE RESOURCES (Ingress / HTTPRoute / Traefik Middleware) ──
if [ "$TARGET" == "all" ] || [ "$TARGET" == "exposure" ]; then
sep "6. Orphaned exposure resources"
HR_CRD=false
kubectl get crd httproutes.gateway.networking.k8s.io >/dev/null 2>&1 && HR_CRD=true
MW_API=""
for g in traefik.io traefik.containo.us; do
  if kubectl get crd "middlewares.$g" >/dev/null 2>&1; then MW_API="$g"; break; fi
done
info "Gateway API HTTPRoute CRD: $($HR_CRD && echo present || echo 'absent (HTTPRoute cases skipped)')"
info "Traefik Middleware CRD:    ${MW_API:-absent (Middleware cases skipped)}"
IR_API=""
for g in traefik.io traefik.containo.us; do
  if kubectl get crd "ingressroutes.$g" >/dev/null 2>&1; then IR_API="$g"; break; fi
done
info "Traefik IngressRoute CRD:  ${IR_API:-absent (IngressRoute cases skipped)}"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# The 'ok' cases need a live backend: make sure the control service exists.
make_ok_service "$ns" >/dev/null
# Ingress whose only backend Service does not exist            -> REPORTED
# Ingress whose backend exists (+ uses a Middleware, see below) -> NOT reported
# Ingress with one live and one missing backend                 -> NOT reported
kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: garbage-ing-orphan
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  rules:
    - host: garbage-orphan.$ns.example.test
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: garbage-gone-svc
                port:
                  number: 80
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: garbage-ing-ok
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
  annotations:
    traefik.ingress.kubernetes.io/router.middlewares: $ns-garbage-mw-used@kubernetescrd
spec:
  rules:
    - host: garbage-ok.$ns.example.test
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: garbage-ok-svc
                port:
                  number: 80
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: garbage-ing-mixed
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  rules:
    - host: garbage-mixed.$ns.example.test
      http:
        paths:
          - path: /live
            pathType: Prefix
            backend:
              service:
                name: garbage-ok-svc
                port:
                  number: 80
          - path: /gone
            pathType: Prefix
            backend:
              service:
                name: garbage-gone-svc-2
                port:
                  number: 80
EOF
ok "Ingresses created ($ns): garbage-ing-orphan (REPORTED), garbage-ing-ok, garbage-ing-mixed (not reported)"
if $HR_CRD; then
kubectl apply -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: garbage-hr-orphan
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  hostnames: ["garbage-hr-orphan.$ns.example.test"]
  rules:
    - backendRefs:
        - name: garbage-gone-svc
          port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: garbage-hr-ok
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  hostnames: ["garbage-hr-ok.$ns.example.test"]
  rules:
    - backendRefs:
        - name: garbage-ok-svc
          port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: garbage-hr-external
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  hostnames: ["garbage-hr-external.$ns.example.test"]
  rules:
    - backendRefs:
        - name: garbage-gone-svc
          port: 80
        - name: backend-in-another-namespace
          namespace: default
          port: 80
EOF
ok "HTTPRoutes created ($ns): garbage-hr-orphan (REPORTED), garbage-hr-ok, garbage-hr-external (not reported)"
fi
if [ -n "$IR_API" ]; then
# IngressRoute whose only backend does not exist -> REPORTED; one with a live
# backend (garbage-ok-svc) and one pointing to a TraefikService -> NOT reported.
kubectl apply -f - <<EOF
apiVersion: $IR_API/v1alpha1
kind: IngressRoute
metadata:
  name: garbage-ir-orphan
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  routes:
    - match: Host(\`garbage-ir-orphan.$ns.example.test\`)
      kind: Rule
      services:
        - name: garbage-gone-svc
          port: 80
---
apiVersion: $IR_API/v1alpha1
kind: IngressRoute
metadata:
  name: garbage-ir-ok
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  routes:
    - match: Host(\`garbage-ir-ok.$ns.example.test\`)
      kind: Rule
      services:
        - name: garbage-ok-svc
          port: 80
---
apiVersion: $IR_API/v1alpha1
kind: IngressRoute
metadata:
  name: garbage-ir-traefikservice
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  routes:
    - match: Host(\`garbage-ir-tsvc.$ns.example.test\`)
      kind: Rule
      services:
        - name: some-traefik-service
          kind: TraefikService
EOF
ok "IngressRoutes created ($ns): garbage-ir-orphan (REPORTED), garbage-ir-ok, garbage-ir-traefikservice (not reported)"
fi
if [ -n "$MW_API" ]; then
kubectl apply -f - <<EOF
apiVersion: $MW_API/v1alpha1
kind: Middleware
metadata:
  name: garbage-mw-orphan
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  stripPrefix:
    prefixes: ["/garbage"]
---
apiVersion: $MW_API/v1alpha1
kind: Middleware
metadata:
  name: garbage-mw-used
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  stripPrefix:
    prefixes: ["/garbage-used"]
EOF
ok "Middlewares created ($ns): garbage-mw-orphan (REPORTED), garbage-mw-used (referenced by garbage-ing-ok, not reported)"
fi
done
fi

# ── 7. KNATIVE SERVICES (opt-in: ./generate-garbage.sh knative) ──
# Creates REAL Knative Services (busybox httpd), so it is not part of "all".
#   garbage-ksvc-degraded : live ksvc WITHOUT ConfigMap
#                           -> "Active Knative service with missing OSCAR ConfigMap"
#   garbage-ksvc-rollover : 2 revisions, 100% traffic on the latest one
#                           -> revision ...-00001 REPORTED as obsolete
#   garbage-ksvc-split    : 2 revisions, 50% traffic still on ...-00001
#                           -> NOT reported (still a traffic target)
apply_ksvc() {
  local ns="$1" name="$2" rev="$3" traffic="${4:-}"
  kubectl apply -f - <<EOF
apiVersion: serving.knative.dev/v1
kind: Service
metadata:
  name: $name
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      annotations:
        autoscaling.knative.dev/min-scale: "0"
        garbage-revision: "$rev"
    spec:
      containers:
        - image: busybox:latest
          command: ["httpd", "-f", "-p", "8080"]
          ports:
            - containerPort: 8080
$traffic
EOF
}

if [ "$TARGET" == "knative" ]; then
sep "7. Knative Services (opt-in)"
if ! kubectl get crd services.serving.knative.dev >/dev/null 2>&1; then
  echo "Knative Serving CRDs not found — skipping."
else
  for ns in "${NAMESPACES[@]}"; do
    info "Namespace: $ns (revision 1)"
    # ConfigMaps for rollover/split so ONLY the revision logic is exercised there.
    kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: garbage-ksvc-rollover
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
data:
  note: "control"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: garbage-ksvc-split
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
data:
  note: "control"
EOF
    apply_ksvc "$ns" garbage-ksvc-degraded 1
    apply_ksvc "$ns" garbage-ksvc-rollover 1
    apply_ksvc "$ns" garbage-ksvc-split 1
  done
  info "Waiting for revision 1 to be Ready (up to 180s each)..."
  for ns in "${NAMESPACES[@]}"; do
    kubectl wait --for=condition=Ready ksvc/garbage-ksvc-rollover ksvc/garbage-ksvc-split \
      -n "$ns" --timeout=180s || info "($ns) not Ready in time; revisions may be missing in the report"
  done
  for ns in "${NAMESPACES[@]}"; do
    info "Namespace: $ns (revision 2)"
    apply_ksvc "$ns" garbage-ksvc-rollover 2
    apply_ksvc "$ns" garbage-ksvc-split 2 "$(printf '  traffic:\n    - revisionName: garbage-ksvc-split-00001\n      percent: 50\n    - latestRevision: true\n      percent: 50')"
    ok "Knative Services created ($ns)"
  done
  for ns in "${NAMESPACES[@]}"; do
    echo "  -- $ns --"
    kubectl get ksvc,revision -n "$ns" -l $LABEL
  done
fi
fi

# ── 8. CONTAINER IMAGES ───────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "images" ]; then
sep "8. Container images downloaded without active containers"
NODE="oscar-control-plane"
if docker ps --format '{{.Names}}' | grep -q "^${NODE}$"; then
  info "Downloading test images on the node (this may take a while)..."
  docker exec "$NODE" crictl pull busybox:1.35 2>/dev/null \
    && ok "Image busybox:1.35 downloaded" || true
  docker exec "$NODE" crictl pull busybox:1.36 2>/dev/null \
    && ok "Image busybox:1.36 downloaded" || true
  docker exec "$NODE" crictl pull alpine:3.17 2>/dev/null \
    && ok "Image alpine:3.17 downloaded" || true
  info "Current images on the node:"
  docker exec "$NODE" crictl images
else
  echo "Container '$NODE' not found — skipping images."
fi
fi

# ── Summary ───────────────────────────────────────────────────
echo ""
echo "┌────────────────────────────────────────────────────────┐"
echo "│  Garbage generated in: ${NAMESPACES[*]}"
echo "│                                                        │"
echo "│  Now run, for example:                                 │"
echo "│                                                        │"
echo "│    ./oscar-janitor.sh --all-user-namespaces            │"
echo "│    ./generate-garbage.sh clean    # clean resources    │"
echo "│    ./generate-garbage.sh clean-ns # clean + namespaces│"
echo "└────────────────────────────────────────────────────────┘"
echo ""
echo "Notes:"
echo "  · Everything just generated is RECENT. With the default threshold (-j 3) the"
echo "    age-based findings (Jobs, Pods, unmounted PVCs) must NOT show up yet:"
echo "    that is a negative control. Run oscar-janitor.sh -j 0 to see them now."
echo "  · garbage-ok-svc*, garbage-pvc-mounted, garbage-ing-ok, garbage-ing-mixed,"
echo "    garbage-hr-ok/-external, garbage-ir-ok/-traefikservice and garbage-mw-used are controls: they must never"
echo "    appear in a report."
echo ""
