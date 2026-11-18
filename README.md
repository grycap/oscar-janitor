# oscar-janitor

Tools to detect, and optionally clean up, orphaned Kubernetes resources left
behind by the [OSCAR](https://github.com/grycap/oscar) serverless platform:
finished invocation Jobs and Pods, ConfigMaps and Deployments of deleted
services, obsolete Knative revisions, unused PVCs and dangling exposure
resources (Ingress, HTTPRoute, IngressRoute, Middleware).

Generic tools such as Kor or Popeye do not understand how OSCAR links these
resources to its services. This repository provides two complementary tools
that apply OSCAR-specific detection criteria, plus a generator of test
resources to validate them.

## Repository layout

| Path | Contents |
| --- | --- |
| `bash-scripts/oscar-janitor.sh` | On-demand audit script. Read-only: produces reports and suggested `kubectl` commands, never deletes anything. |
| `bash-scripts/generate-garbage.sh` | Creates reproducible orphaned resources, plus healthy control resources, to test both tools. |
| `oscar-janitor-controller/` | Event-driven Kubernetes controller (Python, [kopf](https://kopf.readthedocs.io/)) that runs the same checks continuously inside the cluster. See its [README](oscar-janitor-controller/README.md). |

## Audit script

Requirements: `bash`, `kubectl` and `jq`, with a kubeconfig pointing at the
cluster.

```bash
cd bash-scripts
./oscar-janitor.sh --all-user-namespaces
```

`--all-user-namespaces` discovers every OSCAR services namespace (any
namespace with a Deployment labelled `serving.knative.dev/service`). Each run
writes a timestamped directory with four outputs:

- `reduced-report.md`: number of findings per category.
- `extended-report.md`: every finding, with its reason and a suggested command.
- `report.json`: the same findings in machine-readable form.
- `cleanup-commands.sh`: suggested `kubectl` commands, for the administrator to review and run manually.

Run it from a writable directory. See `./oscar-janitor.sh --help` for the
available options (checks to run, thresholds, optional cross-check against
the OSCAR API).

## Controller

`oscar-janitor-controller` combines a periodic resync (every 600 s by default)
with reactions to the events that usually leave orphaned resources behind
(deletion of a Deployment or ConfigMap, a Job finishing). Each finding is
published as a Kubernetes Event on the affected resource:

```bash
kubectl get events -A --field-selector reason=OscarJanitorFinding
```

It runs in `dry-run` mode by default and never deletes anything. In
`enforce` mode it only deletes the resource kinds listed in
`OSCAR_ENFORCE_ALLOWED_KINDS` (`Job,Pod` by default), and never touches
resources or namespaces labelled `oscar-janitor.io/protect=true`.

Build, deployment (including leader election with two replicas),
configuration and troubleshooting are documented in
[oscar-janitor-controller/README.md](oscar-janitor-controller/README.md).

## Test resources

```bash
cd bash-scripts
./generate-garbage.sh             # all categories
./generate-garbage.sh jobs        # a single category
./generate-garbage.sh clean       # remove the generated resources
./generate-garbage.sh clean-ns    # also remove the test namespaces
```

Resources are created in `oscar-svc` and in two extra namespaces
(`oscar-svc-team-a`, `oscar-svc-team-b`) that simulate a multi-tenant
setup. Healthy control resources (`garbage-ok-*`) must never be reported.
The StorageClass for test PVCs is set with `PVC_STORAGE_CLASS` (`nfs` by
default).

## Context

This work was developed as part of a Master's thesis on managing orphaned
resources in Kubernetes for serverless platforms, using OSCAR as the case
study. It was validated on a Kind cluster running OSCAR v4.2.3 with Knative
Serving 1.18.
