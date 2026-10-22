#!/bin/sh
# Container entrypoint for oscar-janitor-controller.
#
# kopf elects the active replica by PRIORITY: the replica with the highest
# priority works, the others pause ("Pausing operations in favour of ...") and
# resume if the leader's peering entry expires. Replicas with the SAME priority
# elect nobody: kopf logs "Possibly conflicting operators with the same
# priority" and pauses all of them, including itself, so nothing is reconciled.
#
# So every replica needs a different priority. The start time in milliseconds
# does that, and the newest replica leads, which makes a rolling update hand
# over by itself. (Milliseconds, not nanoseconds: the value is stored as a JSON
# number in the ClusterKopfPeering object and must stay below 2^53.)
#
# Override with OSCAR_JANITOR_PRIORITY=<int> (e.g. to pin a preferred leader).
PRIORITY="${OSCAR_JANITOR_PRIORITY:-$(date +%s%3N)}"

# exec: kopf becomes PID 1 and receives SIGTERM directly (graceful shutdown).
exec kopf run -m oscar_janitor.handlers --all-namespaces \
    --liveness=http://0.0.0.0:8080/healthz \
    --peering=oscar-janitor \
    --priority="$PRIORITY"
