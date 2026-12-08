#!/bin/bash
# Reproduce: scheduler schedules a probe on a node it is also shutting down,
# producing "No executor connection" on the victim node.
#
# Mechanism (see ClusterLabs thread / pe-input-940):
#   In ONE DC transition the scheduler must emit BOTH
#     - do_shutdown(victim)  -> victim controld goes S_NOT_DC -> S_STOPPING,
#                               disconnects from its executor
#     - monitor_0(rsc) on victim -> probe dispatched to a controld that has
#                                    already torn down the executor connection
#   => "Cannot execute monitor ... No executor connection" on the victim.
#
# Requirements for the collision:
#   1. maintenance-mode OFF (otherwise no probe is scheduled)
#   2. victim is ONLINE + member (so it receives the transition graph)
#   3. victim is NOT the DC (original bug is on an S_NOT_DC node)
#   4. victim has the "shutdown" transient attribute set (via attrd, the
#      authority - a raw cibadmin status write does NOT survive attrd resync)
#   5. a resource's state on victim is UNKNOWN so a probe is required
#
# This is inherently racy (the original report: "reproducible from time to
# time"), so we retry in a loop.

set -euo pipefail

ATTEMPTS="${1:-10}"          # how many times to try
PROBE_RSC="${PROBE_RSC:-}"   # resource to force a re-probe on (auto-detect if empty)

echo "=== Shutdown + probe collision reproducer ==="

# --- Pick a victim that is NOT the DC -----------------------------------------
DC="$(crm_mon -1 2>/dev/null | sed -n 's/.*Current DC: \([^ ]*\) .*/\1/p')"
if [[ -z "$DC" ]]; then
    echo "ERROR: could not determine DC (is the cluster running?)" >&2
    exit 1
fi

mapfile -t ONLINE < <(crm_node -l | awk '{print $2}')
VICTIM=""
for n in "${ONLINE[@]}"; do
    [[ "$n" == "$DC" ]] && continue
    # must be currently online
    if crm_mon -1 2>/dev/null | grep -qE "Online:.*\b${n}\b"; then
        VICTIM="$n"
        break
    fi
done

if [[ -z "$VICTIM" ]]; then
    echo "ERROR: no online non-DC node found to use as victim" >&2
    exit 1
fi

echo "DC:     $DC"
echo "Victim: $VICTIM (non-DC, online)"

# --- Pick a resource to force a re-probe on -----------------------------------
if [[ -z "$PROBE_RSC" ]]; then
    PROBE_RSC="$(crm_mon -1 --output-as=xml 2>/dev/null \
        | grep -oP '(?<=<resource id=")[^"]+' | head -n1 || true)"
fi
if [[ -z "$PROBE_RSC" ]]; then
    echo "ERROR: no resource found to probe; set PROBE_RSC=<id>" >&2
    exit 1
fi
echo "Probe resource: $PROBE_RSC"
echo

# --- Pre-flight: maintenance mode must be OFF ---------------------------------
MAINT="$(crm_attribute -n maintenance-mode -q 2>/dev/null || echo false)"
if [[ "$MAINT" == "true" ]]; then
    echo "maintenance-mode is ON - disabling it (required for probes)"
    pcs property set maintenance-mode=false
    sleep 2
fi

cleanup() {
    echo
    echo "Cleanup: clearing shutdown attribute on $VICTIM"
    # Clear the shutdown attr so the node is not left marked for shutdown
    attrd_updater -N "$VICTIM" -n shutdown -D 2>/dev/null || true
}
trap cleanup EXIT

LOG="/tmp/victim-${VICTIM}.log"

for ((i = 1; i <= ATTEMPTS; i++)); do
    echo "--- Attempt $i/$ATTEMPTS ---"

    # Victim must still be online and not have become the DC
    NEWDC="$(crm_mon -1 2>/dev/null | sed -n 's/.*Current DC: \([^ ]*\) .*/\1/p')"
    if [[ "$NEWDC" == "$VICTIM" ]]; then
        echo "  Victim became DC; skipping (re-run to pick another)."
        break
    fi
    if ! crm_mon -1 2>/dev/null | grep -qE "Online:.*\b${VICTIM}\b"; then
        echo "  Victim offline; waiting for it to rejoin..."
        sleep 5
        continue
    fi

    # Start capturing the victim's log from 'now'
    ssh "$VICTIM" "journalctl -u pacemaker -n 0 -f" > "$LOG" 2>&1 &
    LOG_PID=$!
    sleep 1

    # Trigger BOTH halves as close together as possible so the DC sees them in
    # one transition:
    #   (a) force a pending probe of PROBE_RSC on the victim
    #   (b) mark the victim for shutdown via attrd
    crm_resource --cleanup -r "$PROBE_RSC" -N "$VICTIM" >/dev/null 2>&1 || true
    attrd_updater -N "$VICTIM" -n shutdown -U "$(date +%s)"

    # Let the transition run
    sleep 8

    kill "$LOG_PID" 2>/dev/null || true
    wait "$LOG_PID" 2>/dev/null || true

    if grep -qiE "no executor connection|hash_table.*NULL" "$LOG"; then
        echo
        echo "  *** REPRODUCED on attempt $i ***"
        grep -iE "no executor connection|hash_table.*NULL|S_STOPPING|do_shutdown" "$LOG" || true
        echo
        echo "Full victim log: $LOG"
        exit 0
    fi

    echo "  No error this round."
    # Clear the shutdown attr before the next attempt and wait for rejoin
    attrd_updater -N "$VICTIM" -n shutdown -D 2>/dev/null || true
    sleep 5
done

echo
echo "Did not reproduce in $ATTEMPTS attempts."
echo "Last victim log: $LOG"
echo "Tips: increase attempts ($0 50), ensure the victim has resources whose"
echo "      state can be made unknown, and confirm maintenance-mode is off."
exit 1
