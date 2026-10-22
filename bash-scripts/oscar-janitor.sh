#!/usr/bin/env bash
#
# oscar-janitor.sh - Audit of unused resources in an OSCAR cluster
# (https://oscar.grycap.net/, GRyCAP - Universitat Politecnica de Valencia)
#
# OSCAR deploys each service/function in a services namespace
# (default "oscar-svc") as: ConfigMap (FDL definition), Deployment+Service
# (synchronous invocation via Knative/OpenFaaS) and a Kubernetes Job for each
# asynchronous invocation. This script specifically looks for:
#
# 1. Completed invocation jobs (the main cause of garbage accumulation in OSCAR if no TTL is configured)
# 2. Residual pods (Completed/Failed/Evicted) from those jobs, and unhealthy pods stuck in CrashLoopBackOff
# 3. Orphaned service ConfigMaps (without a Deployment/Job referencing them)
# 4. Synchronous invocation Deployments/Services without an associated Service ConfigMap
# 5. Knative revisions that are no longer the latest in their configuration
# 6. PVCs that are not bound or mounted in the service namespace
# 7. Orphaned exposure resources: Ingress, HTTPRoute, IngressRoute, Traefik Middleware
# 8. (Optional) Cross-reference with the OSCAR API (/system/services) to know for sure which services are still active
#
# It can audit a single services namespace (-s/--services-namespace, as
# before) OR, with --all-user-namespaces, auto-discover and iterate over
# every OSCAR services namespace in the cluster (useful for multi-tenant
# deployments where each user/team has their own namespace).
#
# Output: reduced-report.md, extended-report.md, report.json and
# cleanup-commands.sh. It NEVER deletes anything automatically.
#
# What to audit can be controlled by CLI (--checks) or by a JSON configuration file.
# CLI flags always take precedence over the configuration file.
#
set -uo pipefail
# ---------------------------------------------------------------------------
# Default values
# ---------------------------------------------------------------------------
SVC_NS="oscar-svc"
MANAGER_NS="oscar"
KCTX=""
OUTPUT_DIR=""
STALE_JOB_DAYS=3
CRASHLOOP_RESTART_THRESHOLD=5
API_URL=""
API_USER=""
API_PASS=""
CONFIG_FILE=""
EMIT_JSON=true
CHECKS_OVERRIDE=""   # If defined via --checks, it replaces what the config says.
DO_JOBS=true
DO_PODS=true
DO_CONFIGMAPS=true
DO_DEPLOY_SVC=true
DO_KNATIVE=true
DO_PVCS=true
DO_EXPOSURE=true

# --- multi-namespace discovery -----------------------------------------
ALL_USER_NS=false
# Label used to discover OSCAR service namespaces when --all-user-namespaces
# is used without --namespace-label-selector. OSCAR deploys synchronous
# services via Knative Serving, and the Deployments it creates carry the
# label "serving.knative.dev/service=<service-name>", so any namespace
# containing at least one such Deployment is treated as an OSCAR services
# namespace. Override with --namespace-label-selector if your cluster uses
# a different convention (e.g. one namespace per user with its own label).
NS_DISCOVERY_LABEL="serving.knative.dev/service"
# PVCs that belong to the OSCAR platform itself (space-separated names). They
# are mounted by the services, but would look "unmounted" in a namespace with
# no services, so the unmounted-PVC check never reports them. Override with
# the PVC_SYSTEM_NAMES environment variable.
PVC_SYSTEM_NAMES="${PVC_SYSTEM_NAMES:-oscar-pvc}"
NS_LABEL_SELECTOR=""
NS_PATTERN=""
declare -a NAMESPACES=()

usage() {
  cat <<EOF
Usage: $0 [options]
Options:
  -f, --config FILE             JSON configuration file (see example below)
  -s, --services-namespace NS   OSCAR services namespace (default: oscar-svc)
                                 Ignored when --all-user-namespaces is used,
                                 except as a fallback if no namespace is discovered.
  -m, --manager-namespace NS    OSCAR Manager namespace (default: oscar)
  -c, --context CTX             Kubeconfig context
  -d, --output-dir DIR          Output directory
  -j, --stale-job-days N        Number of days to consider an invocation job "old" (default: 3).
                                 Also applied to terminated Pods (see check 2).
  -r, --crashloop-threshold N   Minimum restartCount to flag a pod as CrashLoopBackOff (default: 5)
  -a, --api-url URL             Manager URL to cross-reference with /system/services
  -u, --api-user USER           OSCAR Manager basic-auth username
  -p, --api-pass PASS           OSCAR Manager basic-auth password
      --checks LIST            Comma-separated list of checks to execute (jobs,pods,configmaps,deploy_svc,knative,pvcs,exposure)
                                If specified, replace what --config says.
      --all-user-namespaces     Auto-discover ALL OSCAR service namespaces in the
                                 cluster and audit every one of them, instead of
                                 just the namespace given with -s. Discovery uses
                                 --namespace-label-selector if given, otherwise it
                                 looks for namespaces containing Deployments labeled
                                 "$NS_DISCOVERY_LABEL" (set by Knative Serving on
                                 every OSCAR synchronous-invocation Deployment). The
                                 manager namespace is always excluded.
      --namespace-label-selector SEL
                                 Kubernetes label selector (as in 'kubectl get ns -l')
                                 used to discover namespaces when --all-user-namespaces
                                 is set. Overrides the default "$NS_DISCOVERY_LABEL" heuristic.
      --namespace-pattern REGEX Extended-regex filter applied to the discovered
                                 namespace names (bash [[ =~ ]]) when --all-user-namespaces
                                 is set. Namespaces not matching are skipped.
      --no-json                 Do not generate report.json (it IS generated by default)
  -h, --help                    Help
Configuration file (--config), JSON format, all fields optional:
  {
    "services_namespace": "oscar-svc",
    "manager_namespace": "oscar",
    "context": "",
    "stale_job_days": 3,
    "crashloop_restart_threshold": 5,
    "output_dir": "",
    "emit_json": true,
    "all_user_namespaces": false,
    "namespace_label_selector": "",
    "namespace_pattern": "",
    "api": { "url": "", "user": "", "pass": "" },
    "checks": {
      "jobs": true,
      "pods": true,
      "configmaps": true,
      "deploy_svc": true,
      "knative": true,
      "pvcs": true,
      "exposure": true
    }
  }
Priority: CLI flags > configuration file > default values.
Examples:
  $0
  $0 --config oscar-janitor.config.json
  $0 --config oscar-janitor.config.json -j 1     # -j overrides the config
  $0 --checks jobs,pods                        # just those two checks
  $0 --all-user-namespaces                     # audit every OSCAR services namespace found
  $0 --all-user-namespaces --namespace-label-selector "team=data"
EOF
}
# ---------------------------------------------------------------------------
# Step 1: Look for --config / -f in the arguments and load it BEFORE parsing
# the rest, so that the other CLI flags can overwrite their values.
# ---------------------------------------------------------------------------
_args=("$@")
for ((i=0; i<${#_args[@]}; i++)); do
  if [[ "${_args[$i]}" == "-f" || "${_args[$i]}" == "--config" ]]; then
    CONFIG_FILE="${_args[$((i+1))]:-}"
    break
  fi
done
load_config() {
  local f="$1"
  command -v jq >/dev/null 2>&1 || { echo "ERROR: 'jq' is required to read --config."; exit 1; }
  [[ -f "$f" ]] || { echo "ERROR: The configuration file does not exist.: $f"; exit 1; }
  jq -e . "$f" >/dev/null 2>&1 || { echo "ERROR: '$f' is not valid JSON."; exit 1; }
  local v
  v=$(jq -r '.services_namespace // empty' "$f");   [[ -n "$v" ]] && SVC_NS="$v"
  v=$(jq -r '.manager_namespace // empty' "$f");     [[ -n "$v" ]] && MANAGER_NS="$v"
  v=$(jq -r '.context // empty' "$f");               [[ -n "$v" ]] && KCTX="$v"
  v=$(jq -r '.stale_job_days // empty' "$f");        [[ -n "$v" ]] && STALE_JOB_DAYS="$v"
  v=$(jq -r '.crashloop_restart_threshold // empty' "$f"); [[ -n "$v" ]] && CRASHLOOP_RESTART_THRESHOLD="$v"
  v=$(jq -r '.output_dir // empty' "$f");            [[ -n "$v" ]] && OUTPUT_DIR="$v"
  v=$(jq -r 'if .emit_json == false then "false" else empty end' "$f"); [[ -n "$v" ]] && EMIT_JSON=false
  v=$(jq -r 'if .all_user_namespaces == true then "true" else empty end' "$f"); [[ -n "$v" ]] && ALL_USER_NS=true
  v=$(jq -r '.namespace_label_selector // empty' "$f"); [[ -n "$v" ]] && NS_LABEL_SELECTOR="$v"
  v=$(jq -r '.namespace_pattern // empty' "$f");     [[ -n "$v" ]] && NS_PATTERN="$v"
  v=$(jq -r '.api.url // empty' "$f");               [[ -n "$v" ]] && API_URL="$v"
  v=$(jq -r '.api.user // empty' "$f");              [[ -n "$v" ]] && API_USER="$v"
  v=$(jq -r '.api.pass // empty' "$f");              [[ -n "$v" ]] && API_PASS="$v"
  v=$(jq -r 'if .checks.jobs == false then "false" else empty end' "$f");        [[ -n "$v" ]] && DO_JOBS=false
  v=$(jq -r 'if .checks.pods == false then "false" else empty end' "$f");        [[ -n "$v" ]] && DO_PODS=false
  v=$(jq -r 'if .checks.configmaps == false then "false" else empty end' "$f");  [[ -n "$v" ]] && DO_CONFIGMAPS=false
  v=$(jq -r 'if .checks.deploy_svc == false then "false" else empty end' "$f");  [[ -n "$v" ]] && DO_DEPLOY_SVC=false
  v=$(jq -r 'if .checks.knative == false then "false" else empty end' "$f");     [[ -n "$v" ]] && DO_KNATIVE=false
  v=$(jq -r 'if .checks.pvcs == false then "false" else empty end' "$f");        [[ -n "$v" ]] && DO_PVCS=false
  v=$(jq -r 'if .checks.exposure == false then "false" else empty end' "$f");    [[ -n "$v" ]] && DO_EXPOSURE=false
}
[[ -n "$CONFIG_FILE" ]] && load_config "$CONFIG_FILE"
# ---------------------------------------------------------------------------
# Step 2: Normal argument parsing (overwrites the loaded config file)
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--config) shift 2 ;;   # Already loaded
    -s|--services-namespace) SVC_NS="$2"; shift 2 ;;
    -m|--manager-namespace) MANAGER_NS="$2"; shift 2 ;;
    -c|--context) KCTX="$2"; shift 2 ;;
    -d|--output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    -j|--stale-job-days) STALE_JOB_DAYS="$2"; shift 2 ;;
    -r|--crashloop-threshold) CRASHLOOP_RESTART_THRESHOLD="$2"; shift 2 ;;
    -a|--api-url) API_URL="$2"; shift 2 ;;
    -u|--api-user) API_USER="$2"; shift 2 ;;
    -p|--api-pass) API_PASS="$2"; shift 2 ;;
    --checks) CHECKS_OVERRIDE="$2"; shift 2 ;;
    --all-user-namespaces) ALL_USER_NS=true; shift ;;
    --namespace-label-selector) NS_LABEL_SELECTOR="$2"; shift 2 ;;
    --namespace-pattern) NS_PATTERN="$2"; shift 2 ;;
    --no-json) EMIT_JSON=false; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1"; usage; exit 1 ;;
  esac
done
[[ -z "$OUTPUT_DIR" ]] && OUTPUT_DIR="./oscar-janitor-report-$(date +%Y%m%d-%H%M%S)"
# --checks completely override what the config (whitelist) says.
if [[ -n "$CHECKS_OVERRIDE" ]]; then
  DO_JOBS=false; DO_PODS=false; DO_CONFIGMAPS=false; DO_DEPLOY_SVC=false; DO_KNATIVE=false; DO_PVCS=false; DO_EXPOSURE=false
  IFS=',' read -ra _sel <<< "$CHECKS_OVERRIDE"
  for c in "${_sel[@]}"; do
    case "$c" in
      jobs) DO_JOBS=true ;;
      pods) DO_PODS=true ;;
      configmaps) DO_CONFIGMAPS=true ;;
      deploy_svc) DO_DEPLOY_SVC=true ;;
      knative) DO_KNATIVE=true ;;
      pvcs) DO_PVCS=true ;;
      exposure) DO_EXPOSURE=true ;;
      *) echo "NOTICE: Unknown check in --checks: '$c' (ignored)" ;;
    esac
  done
fi
KCTL="kubectl"
[[ -n "$KCTX" ]] && KCTL="kubectl --context=$KCTX"
command -v jq >/dev/null 2>&1 || { echo "ERROR: 'jq' is required."; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "ERROR: 'kubectl' is required."; exit 1; }
$KCTL cluster-info >/dev/null 2>&1 || { echo "ERROR: It cannot connect to the cluster."; exit 1; }

# ---------------------------------------------------------------------------
# Namespace resolution: either a single namespace (-s, as before) or
# auto-discovery of every OSCAR services namespace (--all-user-namespaces).
# ---------------------------------------------------------------------------
discover_service_namespaces() {
  local -a candidate=()
  local ns
  if [[ -n "$NS_LABEL_SELECTOR" ]]; then
    mapfile -t candidate < <($KCTL get ns -l "$NS_LABEL_SELECTOR" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  else
    mapfile -t candidate < <( {
      $KCTL get job -A -l "$NS_DISCOVERY_LABEL" -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null
      $KCTL get deploy -A -l "$NS_DISCOVERY_LABEL" -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null
      $KCTL get configmap -A -l "$NS_DISCOVERY_LABEL" -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null
    } | sort -u )
  fi
  NAMESPACES=()
  for ns in "${candidate[@]}"; do
    [[ -z "$ns" ]] && continue
    [[ "$ns" == "$MANAGER_NS" ]] && continue
    if [[ -n "$NS_PATTERN" ]] && ! [[ "$ns" =~ $NS_PATTERN ]]; then
      continue
    fi
    NAMESPACES+=("$ns")
  done
}

if $ALL_USER_NS; then
  echo "==> Discovering OSCAR service namespaces (--all-user-namespaces)..."
  discover_service_namespaces
  if [[ ${#NAMESPACES[@]} -eq 0 ]]; then
    echo "WARNING: No namespace was auto-discovered (no resources labeled '$NS_DISCOVERY_LABEL' found,"
    echo "         and/or --namespace-label-selector/--namespace-pattern excluded everything)."
    echo "         Falling back to the configured services namespace: '$SVC_NS'."
    $KCTL get ns "$SVC_NS" >/dev/null 2>&1 || { echo "ERROR: namespace '$SVC_NS' does not exist either. Use -s or --namespace-label-selector."; exit 1; }
    NAMESPACES=("$SVC_NS")
  fi
else
  $KCTL get ns "$SVC_NS" >/dev/null 2>&1 || { echo "ERROR: namespace does not exist. '$SVC_NS'. Use -s to specify the correct namespace."; exit 1; }
  NAMESPACES=("$SVC_NS")
fi

mkdir -p "$OUTPUT_DIR"
REDUCED="$OUTPUT_DIR/reduced-report.md"
EXTENDED="$OUTPUT_DIR/extended-report.md"
JSON_OUT="$OUTPUT_DIR/report.json"
COMMANDS="$OUTPUT_DIR/cleanup-commands.sh"
FINDINGS="$OUTPUT_DIR/.findings.tsv"
FINDINGS_JSONL="$OUTPUT_DIR/.findings.jsonl"
: > "$FINDINGS"
: > "$FINDINGS_JSONL"
# Human-readable age from seconds: "5 hours" below one day, "3 days" otherwise.
fmt_age() {
  local s="$1"
  if (( s < 3600 )); then echo "$(( s / 60 )) minutes"
  elif (( s < 86400 )); then echo "$(( s / 3600 )) hours"
  else echo "$(( s / 86400 )) days"; fi
}

add_finding() {
 # $1 category, $2 namespace, $3 resource, $4 detail, $5 command
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >> "$FINDINGS"
  if $EMIT_JSON; then
    jq -nc --arg cat "$1" --arg ns "$2" --arg res "$3" --arg det "$4" --arg cmd "$5" \
      '{category:$cat, namespace:$ns, resource:$res, detail:$det, command:$cmd}' >> "$FINDINGS_JSONL"
  fi
}
NOW_EPOCH=$(date +%s)
STALE_SECONDS=$(( STALE_JOB_DAYS * 86400 ))
echo "==> OSCAR audit initiated"
if $ALL_USER_NS; then
  echo "==> Mode: --all-user-namespaces (${#NAMESPACES[@]} namespace(s)): ${NAMESPACES[*]}"
else
  echo "==> Service namespace: $SVC_NS"
fi
[[ -n "$CONFIG_FILE" ]] && echo "==> Config loaded from: $CONFIG_FILE"
echo "==> Active checks: jobs=$DO_JOBS pods=$DO_PODS configmaps=$DO_CONFIGMAPS deploy_svc=$DO_DEPLOY_SVC knative=$DO_KNATIVE pvcs=$DO_PVCS exposure=$DO_EXPOSURE"
echo "==> Output: $OUTPUT_DIR"
# ---------------------------------------------------------------------------
# 0. (Optional) List of current services via OSCAR API (global, not tied to
#    a single namespace).
# ---------------------------------------------------------------------------
API_SERVICES_FILE="$OUTPUT_DIR/.api-services.txt"
: > "$API_SERVICES_FILE"
HAS_API_LIST=false
if [[ -n "$API_URL" ]]; then
  echo "  -> Querying $API_URL/system/services ..."
  if [[ -n "$API_USER" ]]; then
    curl -sk -u "${API_USER}:${API_PASS}" "${API_URL%/}/system/services" -o "$OUTPUT_DIR/.api-services.json" 2>/dev/null
  else
    curl -sk "${API_URL%/}/system/services" -o "$OUTPUT_DIR/.api-services.json" 2>/dev/null
  fi
  if [[ -s "$OUTPUT_DIR/.api-services.json" ]] && jq -e . "$OUTPUT_DIR/.api-services.json" >/dev/null 2>&1; then
    jq -r '.[].name // empty' "$OUTPUT_DIR/.api-services.json" > "$API_SERVICES_FILE" 2>/dev/null
    if [[ -s "$API_SERVICES_FILE" ]]; then
      HAS_API_LIST=true
      echo "     $(wc -l < "$API_SERVICES_FILE" | tr -d ' ') current services according to the API"
    fi
  else
    echo "    The API could not be read (check URL/credentials). We are continuing with Kubernetes heuristics only."
  fi
fi
service_exists_in_api() {
  $HAS_API_LIST || return 1
  grep -qxF "$1" "$API_SERVICES_FILE"
}

# ---------------------------------------------------------------------------
# Per-namespace audit: runs checks 1-6 against a single services namespace.
# Called once per namespace in $NAMESPACES.
# ---------------------------------------------------------------------------
audit_namespace() {
  local SVC_NS="$1"

  if ! $KCTL get ns "$SVC_NS" >/dev/null 2>&1; then
    echo "WARNING: namespace '$SVC_NS' no longer exists, skipping."
    return
  fi
  echo
  echo "==> Auditing namespace: $SVC_NS"

  # -------------------------------------------------------------------
  # 1. Completed invocation jobs (most important finding in OSCAR)
  # -------------------------------------------------------------------
  if $DO_JOBS; then
    echo "  -> Checking invocation Jobs in $SVC_NS..."
    # A Job is only a cleanup candidate if ALL of the following hold:
    #   1. It has reached a terminal state, i.e. status.conditions contains a
    #      Complete or Failed condition with status=True. This is what
    #      actually distinguishes a finished Job from one that is merely
    #      active, or SUSPENDED (OSCAR uses spec.suspend=true Jobs when Kueue
    #      is enabled, to hold invocations until there are free resources to
    #      admit them -- those have no completionTime/conditions and must
    #      NOT be reported as "Failed").
    #   2. It has a real finish time: status.completionTime for Complete Jobs;
    #      for Failed Jobs (which NEVER get completionTime) the
    #      lastTransitionTime of the Failed condition. It never falls back to
    #      startTime, which would misreport a still-running/suspended Job's
    #      start as if it were a finish.
    #   3. That finish time is older than the configured TTL
    #      (stale-job-days).
    #   4. It is not already covered by its own retention policy, i.e.
    #      spec.ttlSecondsAfterFinished is unset -- if it IS set, Kubernetes
    #      will garbage-collect the Job by itself, so it's not a finding.
    # Age is computed entirely inside jq (fromdateiso8601), instead of
    # shelling out to 'date -d', which is a GNU extension not available on
    # macOS/BSD date.
    while IFS=$'\t' read -r name status completion age; do
      [[ -z "$name" ]] && continue
      [[ -z "$age" || "$age" == "null" ]] && continue
      if [[ "$age" -gt "$STALE_SECONDS" ]]; then
        add_finding "Final invocation job ($status)" "$SVC_NS" "job/$name" \
          "$status $(fmt_age "$age") ago ($completion) -- consider setting JOB_TTL_SECONDS_AFTER_FINISHED in the OSCAR worker to automate this" \
          "kubectl delete job $name -n $SVC_NS"
      fi
    done < <($KCTL get job -n "$SVC_NS" -o json 2>/dev/null | jq -r --argjson now "$NOW_EPOCH" '
        .items[]
        | select((.spec.ttlSecondsAfterFinished // null) == null)
        | (.status.conditions // []) as $conds
        | ( [$conds[] | select(.type == "Complete" and .status == "True")] | length > 0 ) as $cond_complete
        | ( [$conds[] | select(.type == "Failed"   and .status == "True")] | length > 0 ) as $cond_failed
        | ( $cond_complete or ((.status.succeeded // 0) > 0) ) as $is_complete
        | select($is_complete or $cond_failed)
        | ( if $is_complete
              then (.status.completionTime // "")
              else ( [$conds[] | select(.type == "Failed" and .status == "True") | .lastTransitionTime] | max // "" )
            end ) as $completion
        | select($completion != "")
        | ($completion | try fromdateiso8601 catch null) as $comp_epoch
        | select($comp_epoch != null)
        | [
            .metadata.name,
            (if $is_complete then "Complete" else "Failed" end),
            $completion,
            ($now - $comp_epoch | tostring)
          ] | @tsv')
  else
    echo "  -> [omitted] Invocation jobs (disabled by config/--checks)"
  fi

  # -------------------------------------------------------------------
  # 2. Residual Pods of those Jobs (Completed/Failed/Evicted), plus pods stuck
  #    in CrashLoopBackOff (phase stays "Running" so it needs its own check
  #    against containerStatuses[].state.waiting.reason instead of .status.phase)
  #
  #    A terminated Pod is only reported once it is older than the same
  #    threshold used for Jobs (stale-job-days). Otherwise every Pod would be
  #    flagged the moment its Job finishes, and deleting it would throw away
  #    the logs of a recent invocation. Its age is taken from the latest
  #    container finishedAt; if there is none (e.g. Evicted Pods), from
  #    status.startTime, then metadata.creationTimestamp. If no timestamp can
  #    be read at all, the Pod is NOT reported (when in doubt, don't flag).
  # -------------------------------------------------------------------
  if $DO_PODS; then
    echo "  -> Checking residual/unhealthy Pods in $SVC_NS..."
    while IFS=$'\t' read -r name phase reason restarts waiting_reason pod_age; do
      [[ -z "$name" ]] && continue
      [[ "$reason" == "-" ]] && reason=""
      [[ "$waiting_reason" == "-" ]] && waiting_reason=""
      restarts="${restarts:-0}"
      if [[ "$phase" == "Failed" || "$reason" == "Evicted" || "$phase" == "Succeeded" ]]; then
        # Too recent (or age unknown): keep it, its logs may still be needed.
        [[ -z "$pod_age" || "$pod_age" == "-" ]] && continue
        [[ "$pod_age" -le "$STALE_SECONDS" ]] && continue
        add_finding "Residual invocation Pod ($phase${reason:+/$reason})" "$SVC_NS" "pod/$name" \
          "Terminated $(fmt_age "$pod_age") ago -- Terminated Pod from an OSCAR execution that still exists" \
          "kubectl delete pod $name -n $SVC_NS"
      elif [[ "$waiting_reason" == "CrashLoopBackOff" && "$restarts" -ge "$CRASHLOOP_RESTART_THRESHOLD" ]]; then
        add_finding "Pod stuck in CrashLoopBackOff" "$SVC_NS" "pod/$name" \
          "restartCount=$restarts -- the service/invocation behind this pod is failing repeatedly, check logs before deciding whether to fix or remove it" \
          "kubectl logs $name -n $SVC_NS --previous; kubectl describe pod $name -n $SVC_NS"
      fi
    done < <($KCTL get pod -n "$SVC_NS" -o json 2>/dev/null | jq -r --argjson now "$NOW_EPOCH" '
        .items[]
        # When did the Pod finish? Latest container finishedAt, else startTime,
        # else creationTimestamp (ISO-8601 UTC strings sort chronologically).
        | ( [ ((.status.containerStatuses // []) + (.status.initContainerStatuses // []))[]
              | .state.terminated.finishedAt? // empty ] | max ) as $fin
        | ( $fin // .status.startTime // .metadata.creationTimestamp ) as $ts
        | ( if $ts == null then null else ($ts | try fromdateiso8601 catch null) end ) as $ts_epoch
        | [
          .metadata.name,
          .status.phase,
          (.status.reason // "-"),
          ([.status.containerStatuses[]?.restartCount // 0] | add // 0 | tostring),
          ([.status.containerStatuses[]?.state.waiting.reason // empty] | first // "-"),
          (if $ts_epoch == null then "-" else ($now - $ts_epoch | tostring) end)
        ] | @tsv')
  else
    echo "  -> [omitted] Residual/unhealthy Pods (disabled by config/--checks)"
  fi

  # -------------------------------------------------------------------
  # 3 and 4. Orphaned ConfigMaps/Deployments/Services
  # -------------------------------------------------------------------
  local REF_JSON USED_CM CM_NAMES DEPLOY_NAMES SVC_NAMES DEPLOY_MAP SVC_MAP DEPLOY_SVC_NAMES KSVC_NAMES KSVC_AVAILABLE
  if $DO_CONFIGMAPS || $DO_DEPLOY_SVC; then
    echo "  -> Cross-referencing ConfigMaps / Deployments / Services in $SVC_NS..."
    REF_JSON=$($KCTL get deploy,job,cronjob -n "$SVC_NS" -o json 2>/dev/null)
    USED_CM=$(echo "$REF_JSON" | jq -r '
        [.. | objects | (.configMap?.name, .configMapRef?.name, .configMapKeyRef?.name)]
        | map(select(. != null)) | .[]' 2>/dev/null | sort -u)
    CM_NAMES=$($KCTL get configmap -n "$SVC_NS" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    DEPLOY_NAMES=$($KCTL get deploy -n "$SVC_NS" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    SVC_NAMES=$($KCTL get svc -n "$SVC_NS" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    # Knative appends revision suffixes to the resources it creates (service
    # "foo" -> Deployment "foo-00001-deployment", Service "foo-00001-private"),
    # so comparing resource names literally makes every healthy service look
    # orphaned. Resources are matched by their OSCAR service *base name*, read
    # from the $NS_DISCOVERY_LABEL label (serving.knative.dev/service), falling
    # back to the resource's own name when the label is absent.
    # Output: one "<resource name><TAB><base service name>" line per resource.
    DEPLOY_MAP=$($KCTL get deploy -n "$SVC_NS" -o json 2>/dev/null | jq -r --arg k "$NS_DISCOVERY_LABEL" \
        '.items[] | [.metadata.name, (.metadata.labels[$k] // .metadata.name)] | @tsv')
    SVC_MAP=$($KCTL get svc -n "$SVC_NS" -o json 2>/dev/null | jq -r --arg k "$NS_DISCOVERY_LABEL" \
        '.items[] | [.metadata.name, (.metadata.labels[$k] // .metadata.name)] | @tsv')
    DEPLOY_SVC_NAMES=$(cut -f2 <<< "$DEPLOY_MAP" | sort -u)
    # Knative Services (ksvc) that exist in this namespace. A Deployment owned
    # by a live ksvc is an ACTIVE OSCAR service (Knative recreates it and
    # garbage-collects it on its own), never a leftover Deployment. If the
    # Knative CRD is not installed, KSVC_AVAILABLE stays false and the
    # ConfigMap-based heuristic below is used unchanged.
    KSVC_AVAILABLE=false
    KSVC_NAMES=""
    if KSVC_NAMES=$($KCTL get ksvc -n "$SVC_NS" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null); then
      KSVC_AVAILABLE=true
    fi
  fi
  if $DO_CONFIGMAPS; then
    while IFS= read -r cm; do
      [[ -z "$cm" ]] && continue
      # Auto-injected by Kubernetes in every namespace; never an OSCAR service.
      [[ "$cm" == "kube-root-ca.crt" ]] && continue
      # Referenced if a Deployment/Job mounts it, or if a Deployment belongs to
      # the OSCAR service with this name (base name via the Knative label).
      referenced=$( { grep -qxF "$cm" <<< "$USED_CM" || grep -qxF "$cm" <<< "$DEPLOY_SVC_NAMES" || grep -qxF "$cm" <<< "$KSVC_NAMES"; } && echo yes || echo no)
      if $HAS_API_LIST; then
        if ! service_exists_in_api "$cm"; then
          add_finding "ConfigMap with no associated OSCAR service (confirmed via API)" "$SVC_NS" "$cm" \
            "Does not appear in GET /system/services and referenced=$referenced" \
            "kubectl delete configmap $cm -n $SVC_NS"
        fi
      elif [[ "$referenced" == "no" ]]; then
        add_finding "Possibly orphaned service ConfigMap" "$SVC_NS" "$cm" \
          "No Deployment/Job references it -- verify in the OSCAR Dashboard/CLI that the service no longer exists before deleting" \
          "kubectl get configmap $cm -n $SVC_NS -o yaml   # review before running: kubectl delete configmap $cm -n $SVC_NS"
      fi
    done <<< "$CM_NAMES"
  else
    echo "  -> [omitted] Orphaned ConfigMaps (disabled by config/--checks)"
  fi
  if $DO_DEPLOY_SVC; then
    while IFS=$'\t' read -r dep base; do
      [[ -z "$dep" ]] && continue
      has_cm=$(grep -qxF "$base" <<< "$CM_NAMES" && echo yes || echo no)
      is_ksvc=no
      if $KSVC_AVAILABLE && grep -qxF "$base" <<< "$KSVC_NAMES"; then is_ksvc=yes; fi
      if $HAS_API_LIST && ! service_exists_in_api "$base"; then
        if [[ "$is_ksvc" == "yes" ]]; then
          # Deleting the Deployment would be pointless (Knative recreates it):
          # the leftover is the Knative Service itself.
          add_finding "Deployment with no associated OSCAR service (confirmed via API)" "$SVC_NS" "deploy/$dep" \
            "Knative Service '$base' exists but does not appear in GET /system/services" \
            "kubectl delete ksvc $base -n $SVC_NS   # Knative removes the Deployment by itself"
        else
          add_finding "Deployment with no associated OSCAR service (confirmed via API)" "$SVC_NS" "deploy/$dep" \
            "Service '$base' does not appear in GET /system/services" \
            "kubectl delete deployment $dep -n $SVC_NS"
        fi
      elif [[ "$is_ksvc" == "yes" ]]; then
        # Live Knative service: not a leftover. If its ConfigMap is missing the
        # service is degraded (it will fail to mount /oscar/config on scale-up).
        if [[ "$has_cm" == "no" ]]; then
          add_finding "Active Knative service with missing OSCAR ConfigMap" "$SVC_NS" "deploy/$dep" \
            "Knative Service '$base' exists but ConfigMap '$base' does not -- the service is likely to fail when it scales up. Do NOT delete the Deployment" \
            "kubectl get ksvc $base -n $SVC_NS; kubectl get configmap $base -n $SVC_NS   # restore the ConfigMap or redeploy the service"
        fi
      elif ! $HAS_API_LIST && [[ "$has_cm" == "no" ]]; then
       add_finding "Deployment with no associated service ConfigMap" "$SVC_NS" "deploy/$dep" \
          "ConfigMap '$base' does not exist -- possible leftover from a partially deleted service" \
          "kubectl get deployment $dep -n $SVC_NS -o yaml   # review before deleting"
      fi
    done <<< "$DEPLOY_MAP"
    while IFS=$'\t' read -r svc base; do
      [[ -z "$svc" || "$svc" == "oscar" ]] && continue
      has_dep=$( { grep -qxF "$base" <<< "$DEPLOY_SVC_NAMES" || grep -qxF "$base" <<< "$KSVC_NAMES"; } && echo yes || echo no)
      if [[ "$has_dep" == "no" ]]; then
        ep_count=$($KCTL get endpoints "$svc" -n "$SVC_NS" -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null | wc -w)
        if [[ "$ep_count" -eq 0 ]]; then
          add_finding "Service with no associated Deployment/endpoints" "$SVC_NS" "svc/$svc" \
            "No matching Deployment found and 0 active endpoints" \
            "kubectl delete service $svc -n $SVC_NS"
        fi
      fi
    done <<< "$SVC_MAP"
  else
    echo "  -> [omitted] Orphaned Deployments/Services (disabled by config/--checks)"
  fi

  # -------------------------------------------------------------------
  # 5. Knative Revisions that are no longer the latest for their Configuration
  # -------------------------------------------------------------------
  if $DO_KNATIVE; then
    if $KCTL get crd revisions.serving.knative.dev >/dev/null 2>&1; then
      echo "  -> Checking Knative Revisions in $SVC_NS..."
      local LATEST_READY_JSON
      LATEST_READY_JSON=$($KCTL get configurations.serving.knative.dev -n "$SVC_NS" -o json 2>/dev/null | \
        jq -c '[.items[] | {name: .metadata.name, latest: (.status.latestReadyRevisionName // "")}]' 2>/dev/null)
      [[ -z "$LATEST_READY_JSON" ]] && LATEST_READY_JSON="[]"
      # A Revision that is a traffic target of a Knative Service (rollback,
      # traffic split) is in use even if it is not the latest ready one. If the
      # traffic targets cannot be read, no Revision is reported (when in doubt,
      # don't flag).
      local TRAFFIC_REVS="" TRAFFIC_OK=false KSVC_JSON=""
      if KSVC_JSON=$($KCTL get ksvc -n "$SVC_NS" -o json 2>/dev/null) && [[ -n "$KSVC_JSON" ]]; then
        TRAFFIC_REVS=$(jq -r '[.items[].status.traffic[]?.revisionName // empty] | unique | .[]' <<< "$KSVC_JSON" 2>/dev/null)
        TRAFFIC_OK=true
      fi
      $TRAFFIC_OK || echo "     NOTICE: could not read Knative traffic targets; Revisions will not be reported"
      while IFS=$'\t' read -r rev config; do
        [[ -z "$rev" ]] && continue
        latestReady=$(echo "$LATEST_READY_JSON" | jq -r --arg c "$config" '.[] | select(.name==$c) | .latest' 2>/dev/null)
        if $TRAFFIC_OK && [[ -n "$latestReady" && "$rev" != "$latestReady" ]]; then
          grep -qxF "$rev" <<< "$TRAFFIC_REVS" && continue   # still a traffic target
          add_finding "Obsolete Knative Revision" "$SVC_NS" "revision/$rev" \
            "Not the latestReadyRevisionName for Configuration '$config' (currently: $latestReady)" \
            "kubectl delete revision $rev -n $SVC_NS"
        fi
      done < <($KCTL get revisions.serving.knative.dev -n "$SVC_NS" -o json 2>/dev/null | \
        jq -r '.items[] | [.metadata.name, (.metadata.labels["serving.knative.dev/configuration"] // "-")] | @tsv' 2>/dev/null)
    else
      echo "  -> Knative not detected in cluster (CRD revisions.serving.knative.dev missing), skipping check"
    fi
  else
    echo "  -> [omitted] Knative Revisions (disabled by config/--checks)"
  fi

  # -------------------------------------------------------------------
  # 6. PVCs without binding, or Bound but not mounted by any workload
  # -------------------------------------------------------------------
  if $DO_PVCS; then
    echo "  -> Checking PVCs in $SVC_NS..."
    # PVCs referenced (persistentVolumeClaim.claimName) by any Pod, Deployment,
    # Job, CronJob or StatefulSet of the namespace. If this listing fails, the
    # "Bound but not mounted" criterion is skipped entirely: with an empty list
    # every Bound PVC would look unmounted (when in doubt, don't flag).
    local WL_JSON="" USED_PVC_JSON="" PVC_MOUNT_OK=false
    if WL_JSON=$($KCTL get pod,deploy,job,cronjob,statefulset -n "$SVC_NS" -o json 2>/dev/null) && [[ -n "$WL_JSON" ]]; then
      USED_PVC_JSON=$(jq -c '[.. | objects | select(has("persistentVolumeClaim")) | .persistentVolumeClaim.claimName // empty] | unique' <<< "$WL_JSON" 2>/dev/null)
      [[ -n "$USED_PVC_JSON" ]] && PVC_MOUNT_OK=true
    fi
    $PVC_MOUNT_OK || echo "     NOTICE: could not list the workloads of $SVC_NS; Bound PVCs will not be checked for being unmounted"
    [[ -z "$USED_PVC_JSON" ]] && USED_PVC_JSON="[]"

    while IFS=$'\t' read -r pvc phase pvc_age mounted; do
      [[ -z "$pvc" ]] && continue
      if [[ "$phase" != "Bound" ]]; then
        add_finding "Unbound PVC" "$SVC_NS" "pvc/$pvc" "Status: $phase" \
          "kubectl get pvc $pvc -n $SVC_NS -o yaml   # review before deleting"
      elif $PVC_MOUNT_OK && [[ "$mounted" == "no" ]]; then
        # Bound but nothing mounts it (e.g. left behind when the Job that used
        # it finished). Skip the OSCAR system PVC(s) and anything too recent:
        # a PVC is often created moments before the Pod that mounts it.
        [[ " $PVC_SYSTEM_NAMES " == *" $pvc "* ]] && continue
        [[ -z "$pvc_age" || "$pvc_age" == "-" ]] && continue
        [[ "$pvc_age" -le "$STALE_SECONDS" ]] && continue
        add_finding "Unmounted PVC" "$SVC_NS" "pvc/$pvc" \
          "Bound, but not mounted by any Pod, Deployment, Job, CronJob or StatefulSet for $(( pvc_age / 86400 )) days -- deleting it may also delete its data (check the PV reclaim policy)" \
          "kubectl get pvc $pvc -n $SVC_NS -o yaml   # review before deleting"
      fi
    done < <($KCTL get pvc -n "$SVC_NS" -o json 2>/dev/null | jq -r --argjson now "$NOW_EPOCH" --argjson used "$USED_PVC_JSON" '
        .items[]
        | .metadata.name as $n
        | (.metadata.creationTimestamp | try fromdateiso8601 catch null) as $c
        | [
            $n,
            (.status.phase // "-"),
            (if $c == null then "-" else ($now - $c | tostring) end),
            (if ($used | index($n)) != null then "yes" else "no" end)
          ] | @tsv' 2>/dev/null)
  else
    echo "  -> [omitted] PVCs (disabled by config/--checks)"
  fi

  # -------------------------------------------------------------------
  # 7. Orphaned exposure resources: Ingress, Gateway API HTTPRoute, Traefik IngressRoute and
  #    Traefik Middleware left behind by a badly deleted OSCAR service.
  #
  #    Conservative rules (same as checks.py):
  #      Ingress / HTTPRoute -> orphan if it has backends and NONE of the
  #        Services it points to exists in the namespace. HTTPRoute backends
  #        in another namespace cannot be verified, so those routes are kept.
  #      Middleware -> orphan if no Ingress (annotation), Traefik IngressRoute
  #        or HTTPRoute (ExtensionRef) of this namespace references it, and no
  #        other Middleware chains it.
  #    CRDs that are not installed mean "not applicable", not an error. If a
  #    source of references cannot be read, the Middleware check is skipped.
  # -------------------------------------------------------------------
  if $DO_EXPOSURE; then
    echo "  -> Checking Ingress/HTTPRoute/Middleware in $SVC_NS..."
    local EMPTY='{"items":[]}' EXP_SVC_JSON="" ING_JSON="" HR_JSON="" IR_JSON="" MW_JSON=""
    local HR_CRD=false IR_CRD=false MW_GROUP="" g="" refs_ok=true REF_JSON=""
    local xname="" xbackends=""

    EXP_SVC_JSON=$($KCTL get svc -n "$SVC_NS" -o json 2>/dev/null | jq -c '[.items[].metadata.name]' 2>/dev/null) || EXP_SVC_JSON=""
    if [[ -z "$EXP_SVC_JSON" ]]; then
      echo "     NOTICE: could not list the Services of $SVC_NS; skipping exposure check"
    else
      # --- Ingress --------------------------------------------------------
      ING_JSON=$($KCTL get ingress -n "$SVC_NS" -o json 2>/dev/null) || ING_JSON=""
      if [[ -n "$ING_JSON" ]]; then
        while IFS=$'\t' read -r xname xbackends; do
          [[ -z "$xname" ]] && continue
          add_finding "Ingress with no existing backend Service" "$SVC_NS" "ingress/$xname" \
            "Backend Service(s) $xbackends do not exist -- possible leftover from a partially deleted exposed service" \
            "kubectl get ingress $xname -n $SVC_NS -o yaml   # review before deleting"
        done < <(jq -r --argjson svcs "$EXP_SVC_JSON" '
            .items[]
            | ( [ .spec.defaultBackend.service.name?, (.spec.rules[]?.http.paths[]?.backend.service.name?) ]
                | map(select(. != null)) | unique ) as $b
            | select(($b | length) > 0
                     and ([ $b[] | select(. as $x | $svcs | index($x)) ] | length) == 0)
            | [.metadata.name, ($b | join(","))] | @tsv' <<< "$ING_JSON" 2>/dev/null)
      fi

      # --- Gateway API HTTPRoute -----------------------------------------
      if $KCTL get crd httproutes.gateway.networking.k8s.io >/dev/null 2>&1; then
        HR_CRD=true
        HR_JSON=$($KCTL get httproutes.gateway.networking.k8s.io -n "$SVC_NS" -o json 2>/dev/null) || HR_JSON=""
        if [[ -n "$HR_JSON" ]]; then
          while IFS=$'\t' read -r xname xbackends; do
            [[ -z "$xname" ]] && continue
            add_finding "HTTPRoute with no existing backend Service" "$SVC_NS" "httproute/$xname" \
              "backendRefs $xbackends do not exist -- possible leftover from a partially deleted exposed service" \
              "kubectl get httproute $xname -n $SVC_NS -o yaml   # review before deleting"
          done < <(jq -r --arg ns "$SVC_NS" --argjson svcs "$EXP_SVC_JSON" '
              .items[]
              | [ .spec.rules[]?.backendRefs[]?
                  | select((.kind // "Service") == "Service" and (.group // "") == "") ] as $refs
              | [ $refs[] | select((.namespace // $ns) == $ns) | .name ] as $local
              | ([ $refs[] | select((.namespace // $ns) != $ns) ] | length) as $ext
              | select(($local | length) > 0 and $ext == 0
                       and ([ $local[] | select(. as $x | $svcs | index($x)) ] | length) == 0)
              | [.metadata.name, ($local | unique | join(","))] | @tsv' <<< "$HR_JSON" 2>/dev/null)
        fi
      fi

      # --- Traefik IngressRoute ------------------------------------------
      # Same rule as Ingress/HTTPRoute: orphan if every referenced Service is in
      # this namespace and none exists. TraefikService and cross-namespace refs
      # cannot be verified, so those routes are kept.
      local IRB_GROUP="" IRB_JSON=""
      for g in traefik.io traefik.containo.us; do
        if $KCTL get crd "ingressroutes.$g" >/dev/null 2>&1; then IRB_GROUP="$g"; break; fi
      done
      if [[ -n "$IRB_GROUP" ]]; then
        IRB_JSON=$($KCTL get "ingressroutes.$IRB_GROUP" -n "$SVC_NS" -o json 2>/dev/null) || IRB_JSON=""
        if [[ -n "$IRB_JSON" ]]; then
          while IFS=$'\t' read -r xname xbackends; do
            [[ -z "$xname" ]] && continue
            add_finding "IngressRoute with no existing backend Service" "$SVC_NS" "ingressroute/$xname" \
              "Backend Service(s) $xbackends do not exist -- possible leftover from a partially deleted exposed service" \
              "kubectl get ingressroute.$IRB_GROUP $xname -n $SVC_NS -o yaml   # review before deleting"
          done < <(jq -r --arg ns "$SVC_NS" --argjson svcs "$EXP_SVC_JSON" '
              .items[]
              | [ .spec.routes[]?.services[]? ] as $refs
              | [ $refs[] | select((.kind // "Service") == "Service" and (.namespace // $ns) == $ns) | .name ] as $local
              | ([ $refs[] | select((.kind // "Service") != "Service" or (.namespace // $ns) != $ns) ] | length) as $unv
              | select(($local | length) > 0 and $unv == 0
                       and ([ $local[] | select(. as $x | $svcs | index($x)) ] | length) == 0)
              | [.metadata.name, ($local | unique | join(","))] | @tsv' <<< "$IRB_JSON" 2>/dev/null)
        fi
      fi

      # --- Traefik Middleware --------------------------------------------
      for g in traefik.io traefik.containo.us; do
        if $KCTL get crd "middlewares.$g" >/dev/null 2>&1; then MW_GROUP="$g"; break; fi
      done
      if [[ -n "$MW_GROUP" ]]; then
        MW_JSON=$($KCTL get "middlewares.$MW_GROUP" -n "$SVC_NS" -o json 2>/dev/null) || MW_JSON=""
        if $KCTL get crd "ingressroutes.$MW_GROUP" >/dev/null 2>&1; then
          IR_CRD=true
          IR_JSON=$($KCTL get "ingressroutes.$MW_GROUP" -n "$SVC_NS" -o json 2>/dev/null) || IR_JSON=""
        fi
        # Every source of references must be readable, otherwise a Middleware
        # could look unreferenced only because a listing failed.
        refs_ok=true
        if [[ -z "$MW_JSON" || -z "$ING_JSON" ]]; then refs_ok=false; fi
        if $HR_CRD && [[ -z "$HR_JSON" ]]; then refs_ok=false; fi
        if $IR_CRD && [[ -z "$IR_JSON" ]]; then refs_ok=false; fi
        if $refs_ok; then
          REF_JSON=$(jq -nc --arg ns "$SVC_NS" \
              --argjson ing "${ING_JSON:-$EMPTY}" --argjson ir "${IR_JSON:-$EMPTY}" \
              --argjson hr "${HR_JSON:-$EMPTY}" --argjson mw "${MW_JSON:-$EMPTY}" '
              {
                # Ingress annotation tokens look like "<namespace>-<name>@kubernetescrd"
                annotation: ( [ $ing.items[]?
                                | (.metadata.annotations["traefik.ingress.kubernetes.io/router.middlewares"] // "")
                                | split(",")[] | gsub("^\\s+|\\s+$"; "") | split("@")[0] | select(. != "") ] | unique ),
                names: ( ( [ $ir.items[]?.spec.routes[]?.middlewares[]?
                             | select((.namespace // $ns) == $ns) | .name ]
                         + [ $hr.items[]?.spec.rules[]?.filters[]?
                             | select(.type == "ExtensionRef" and .extensionRef.kind == "Middleware")
                             | .extensionRef.name ]
                         + [ $mw.items[]?.spec.chain.middlewares[]?.name ] ) | unique )
              }' 2>/dev/null)
          if [[ -n "$REF_JSON" ]]; then
            while IFS= read -r xname; do
              [[ -z "$xname" ]] && continue
              add_finding "Traefik Middleware not referenced by any route" "$SVC_NS" "middleware/$xname" \
                "No Ingress, IngressRoute, HTTPRoute or Middleware chain in this namespace references it (cross-namespace references are not checked)" \
                "kubectl get middleware.$MW_GROUP $xname -n $SVC_NS -o yaml   # review before deleting"
            done < <(jq -r --arg ns "$SVC_NS" --argjson refs "$REF_JSON" '
                .items[] | .metadata.name as $n
                | select(($refs.names | index($n)) == null
                         and ($refs.annotation | index($ns + "-" + $n)) == null)
                | $n' <<< "$MW_JSON" 2>/dev/null)
          else
            echo "     NOTICE: could not compute Middleware references; Middleware check skipped"
          fi
        else
          echo "     NOTICE: could not read every source of Middleware references; Middleware check skipped"
        fi
      fi
    fi
  else
    echo "  -> [omitted] Exposure resources (disabled by config/--checks)"
  fi
}

for _ns in "${NAMESPACES[@]}"; do
  audit_namespace "$_ns"
done

TOTAL_FINDINGS=$(wc -l < "$FINDINGS" | tr -d ' ')
echo
echo "==> Analysis complete. Total findings: $TOTAL_FINDINGS"
# ---------------------------------------------------------------------------
# Reduced report (Markdown)
# ---------------------------------------------------------------------------
CATEGORIES=$(cut -f1 "$FINDINGS" | sort -u)
NS_LIST_STR=$(IFS=', '; echo "${NAMESPACES[*]}")
{
  echo "# Reduced OSCAR audit report"
  echo
  echo "Date: $(date '+%Y-%m-%d %H:%M %Z')"
  if $ALL_USER_NS; then
    echo "Services namespaces (--all-user-namespaces, ${#NAMESPACES[@]}): $NS_LIST_STR"
  else
    echo "Services namespace: $SVC_NS"
  fi
  [[ -n "$CONFIG_FILE" ]] && echo "Config: $CONFIG_FILE"
  echo "OSCAR API cross-check: $($HAS_API_LIST && echo 'yes' || echo 'no (use -a/-u/-p to enable it)')"
  echo "Active checks: jobs=$DO_JOBS pods=$DO_PODS configmaps=$DO_CONFIGMAPS deploy_svc=$DO_DEPLOY_SVC knative=$DO_KNATIVE pvcs=$DO_PVCS exposure=$DO_EXPOSURE"
  echo "CrashLoopBackOff restart threshold: $CRASHLOOP_RESTART_THRESHOLD"
  echo "Total findings: **$TOTAL_FINDINGS**"
  echo
  echo "| Category | Count |"
  echo "|---|---|"
  if [[ "$TOTAL_FINDINGS" -eq 0 ]]; then
    echo "| No findings | 0 |"
  else
    while IFS= read -r cat; do
      count=$(awk -F'\t' -v c="$cat" '$1==c' "$FINDINGS" | wc -l | tr -d ' ')
      echo "| $cat | $count |"
    done <<< "$CATEGORIES"
  fi
  if $ALL_USER_NS && [[ "$TOTAL_FINDINGS" -gt 0 ]]; then
    echo
    echo "| Namespace | Findings |"
    echo "|---|---|"
    while IFS= read -r ns; do
      count=$(awk -F'\t' -v n="$ns" '$2==n' "$FINDINGS" | wc -l | tr -d ' ')
      echo "| $ns | $count |"
    done < <(cut -f2 "$FINDINGS" | sort -u)
  fi
  echo
  echo "> Full details and commands: \`extended-report.md\` and \`cleanup-commands.sh\`"
  $EMIT_JSON && echo "> Structured output: \`report.json\`"
} > "$REDUCED"
# ---------------------------------------------------------------------------
# Extended Report (Markdown)
# ---------------------------------------------------------------------------
{
  echo "# Extended OSCAR audit report"
  echo
  echo "Date: $(date '+%Y-%m-%d %H:%M %Z')"
  if $ALL_USER_NS; then
    echo "Services namespaces (--all-user-namespaces, ${#NAMESPACES[@]}): $NS_LIST_STR"
  else
    echo "Services namespace: $SVC_NS"
  fi
  echo "OSCAR API cross-check: $($HAS_API_LIST && echo 'yes, results marked as confirmed' || echo 'no -- ConfigMap/Deployment findings are heuristic, verify in Dashboard/CLI before deleting')"
  echo
  echo "> No commands were executed automatically."
  echo
  if [[ "$TOTAL_FINDINGS" -eq 0 ]]; then
    echo "No findings were found."
  else
    while IFS= read -r cat; do
      echo "## $cat"
      echo
      echo "| Namespace | Resource | Detail | Suggested command |"
      echo "|---|---|---|---|"
      awk -F'\t' -v c="$cat" '$1==c {print "| "$2" | `"$3"` | "$4" | `"$5"` |"}' "$FINDINGS"
      echo
    done <<< "$CATEGORIES"
  fi
} > "$EXTENDED"
# ---------------------------------------------------------------------------
# JSON Report
# ---------------------------------------------------------------------------
if $EMIT_JSON; then
  if [[ -s "$FINDINGS_JSONL" ]]; then
    FINDINGS_JSON_ARRAY=$(jq -s '.' "$FINDINGS_JSONL")
  else
    FINDINGS_JSON_ARRAY="[]"
  fi
  SUMMARY_JSON=$(echo "$FINDINGS_JSON_ARRAY" | jq '
    group_by(.category) | map({category: .[0].category, count: length})')
  NAMESPACES_JSON=$(printf '%s\n' "${NAMESPACES[@]}" | jq -R . | jq -s .)
  jq -n \
    --arg generated_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg services_namespace "$SVC_NS" \
    --arg manager_namespace "$MANAGER_NS" \
    --arg config_file "$CONFIG_FILE" \
    --argjson all_user_namespaces "$($ALL_USER_NS && echo true || echo false)" \
    --argjson namespaces_audited "$NAMESPACES_JSON" \
    --argjson has_api_list "$($HAS_API_LIST && echo true || echo false)" \
    --argjson stale_job_days "$STALE_JOB_DAYS" \
    --argjson crashloop_restart_threshold "$CRASHLOOP_RESTART_THRESHOLD" \
    --argjson checks "$(jq -n \
        --argjson jobs "$DO_JOBS" --argjson pods "$DO_PODS" \
        --argjson configmaps "$DO_CONFIGMAPS" --argjson deploy_svc "$DO_DEPLOY_SVC" \
        --argjson knative "$DO_KNATIVE" --argjson pvcs "$DO_PVCS" --argjson exposure "$DO_EXPOSURE" \
        '{jobs:$jobs, pods:$pods, configmaps:$configmaps, deploy_svc:$deploy_svc, knative:$knative, pvcs:$pvcs, exposure:$exposure}')" \
    --argjson total "$TOTAL_FINDINGS" \
    --argjson summary "$SUMMARY_JSON" \
    --argjson findings "$FINDINGS_JSON_ARRAY" \
    '{
      generated_at: $generated_at,
      tool: "oscar-janitor.sh",
      services_namespace: (if $all_user_namespaces then null else $services_namespace end),
      all_user_namespaces: $all_user_namespaces,
      namespaces_audited: $namespaces_audited,
      manager_namespace: $manager_namespace,
      config_file: (if $config_file == "" then null else $config_file end),
      api_cross_check: $has_api_list,
      stale_job_days: $stale_job_days,
      crashloop_restart_threshold: $crashloop_restart_threshold,
      checks: $checks,
      total_findings: $total,
      summary_by_category: $summary,
      findings: $findings
    }' > "$JSON_OUT"
fi
# ---------------------------------------------------------------------------
# Cleanup Commands
# ---------------------------------------------------------------------------
{
 echo "#!/usr/bin/env bash"
  echo "# Suggested cleanup commands (OSCAR) - generated $(date '+%Y-%m-%d %H:%M %Z')"
  echo "# Review each line and UNCOMMENT manually what you want to execute."
  echo "# Remember: to delete an entire OSCAR service, prefer 'oscar-cli service remove <name>'"
  echo "# or the Dashboard instead of deleting individual k8s resources -- these commands are for"
  echo "# orphaned leftovers (jobs, pods, configmaps without an active service behind them)."
  echo "set -euo pipefail"
  echo
  if [[ "$TOTAL_FINDINGS" -eq 0 ]]; then
    echo "# No findings."
  else
    awk -F'\t' '{print "# ["$2"] "$4"\n# "$5"\n"}' "$FINDINGS"
  fi
} > "$COMMANDS"
chmod +x "$COMMANDS"
rm -f "$FINDINGS" "$FINDINGS_JSONL" "$API_SERVICES_FILE" "$OUTPUT_DIR/.api-services.json" 2>/dev/null
echo
echo "Reports generated in: $OUTPUT_DIR"
echo "  - $REDUCED"
echo "  - $EXTENDED"
$EMIT_JSON && echo "  - $JSON_OUT"
echo "  - $COMMANDS"
