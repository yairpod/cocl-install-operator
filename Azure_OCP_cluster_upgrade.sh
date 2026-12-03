#!/bin/bash
# Upgrade an OpenShift cluster that runs confidential workers.
#
# PURPOSE
#
# This script implements the upgrade procedure. The ALL_STEPS list below is
# the procedure. Read it first. Every step is one named function, in the order
# an operator must perform it.
#
# Run ./Azure_OCP_cluster_upgrade.sh --list-steps to print the
# procedure without touching a cluster.
#
# docs/azure-openshift-upgrade.md explains each step and shows the equivalent
# manual commands. This script is authoritative for the step order.
#
# Do not paper over a step that fails in a way an operator would need to know
# about. Report it and stop.
#
#
# WHY THE PROCEDURE LOOKS LIKE THIS
#
# A confidential worker boots a custom RHCOS image. Its measurements must
# match what Trustee approved, or the node cannot unlock its disk. Three
# consequences drive the whole order of steps:
#
#   1. Trustee must approve the new image *before* any node reboots into it.
#   2. The MCO must finish upgrading *before* the OS image changes. The OS
#      image carries the kubelet binary. The MCO writes kubelet.service. A
#      4.21 unit around a 4.22 binary kills the kubelet, because 4.22 dropped
#      the --pod-infra-container-image flag that the 4.21 unit passes.
#   3. Nothing else may rewrite the boot image reference while this runs.
#
# Pausing the confidential MachineConfigPool across the cluster upgrade is how
# 2 is achieved. This is the EUS pattern. A paused pool does not block the CVO.
#
#
# KNOWN PROBLEMS THIS PROCEDURE WORKS AROUND
#
# These are defects and rough edges, not design. They are listed here so they
# stay visible instead of disappearing into the code that handles them.
#
#   P1. The MCO boot image controller rewrites the boot image of the
#       MachineSets it manages. It would replace the custom VHD with stock
#       RHCOS, and machines scaled up later could not attest. Worked around
#       with an exclusion label and a Partial selector.
#
#   P2. The opt-out from P1 does not survive a minor upgrade reliably. A newer
#       MCO can add API fields or platform support the old one lacked, and its
#       defaults then apply again. The procedure therefore asserts the opt-out
#       twice: once before, once after.
#
#   P3. Boot image skew enforcement sets Upgradeable=False when a node's RHCOS
#       version drifts from the cluster version. The custom image carries a
#       version the MCO cannot reason about. The switch is cluster-wide, with
#       no per-pool granularity, so the procedure disables it entirely. The
#       MCCBootImageSkewEnforcementNone alert then fires, as designed.
#
#   P4. The operator derives the compute-pcrs Job name from the image
#       pullspec, and treats an existing Job as success. A Job that outlives
#       its ApprovedImage therefore blocks the retry. Worked around with a
#       foreground cascade delete before each create.
#
#   P5. A MachineConfigPool can still report Updated=True for several seconds
#       after osImageURL changes. A wait that starts too early passes on the
#       *previous* rollout. The procedure tolerates the ambiguity and then
#       verifies each node's applied config, which is what actually proves the
#       rollout happened.
#
#   P6. MEASURED ACROSS THREE UPGRADES, NOT REPRODUCED. The extended
#       ignition secret <machineset>-user-data-managed-cocl is a one-time copy
#       of the MCO-owned <pool>-user-data-managed stub, plus a register-server
#       merge entry, the root CA, and a pinned ignition version. The copy is a
#       plain Secret. No owner reference, no controller, nothing reconciles
#       it. Only new machines would suffer; running nodes already hold their
#       config.
#
#       Measured on Azure across a z-stream, a minor upgrade to 4.22.22, and
#       a major upgrade to 5.0.1. The MCO stub did not change on any of them,
#       not one byte, so the copy never needed a rebuild. A scale-up after
#       the minor upgrade produced a node that booted, attested, and joined
#       on the unchanged copy.
#
#       Every release so far emits ignition 3.5.0, including 5.0. The 3.6.0
#       pin is load-bearing and must not be removed.
#
#       Do not rebuild the copy on principle. Capture both secrets before the
#       upgrade and diff them after, with jq -S. Expect exactly three
#       differences: the merge entry, the CA, and the version. Rebuild only
#       if a fourth appears.
#
#       The copy is still unmanaged, so the mechanism remains. A major
#       upgrade was the strongest candidate to trigger it and did not.
#       Divergence driven by time rather than by an upgrade is a separate
#       matter, tracked with the CA rotation work.
#
#   P7. OPEN, NOT HANDLED. Previous ApprovedImages are never revoked, so
#       Trustee keeps approving superseded measurements indefinitely.
#
#
# EXPECTED NOISE
#
# The problems above are real and worked around. These look like failures and
# are not. Each one has already cost someone time.
#
#   N1. oc wait prints, sometimes repeatedly:
#         reflector.go:568] "Warning: watch ended with error"
#         ... "unable to decode an event from the watch stream:
#             http2: client connection lost"
#       The watch drops when the API server restarts, which a cluster upgrade
#       guarantees. client-go relists and carries on, and the wait completes
#       normally. Observed and confirmed on a real 4.21 z-stream run: the
#       warning appeared during the node rollout and the step finished
#       without intervention. Do not kill the run over it.
#
#   N2. The MCCBootImageSkewEnforcementNone alert fires after step 1. That is
#       the intended consequence of P3, not a fault. It stays lit for as long
#       as enforcement is off, so do not silence it permanently.
#
#   N3. step_wait_for_node_rollout may print "the pool reported no pending
#       change within 180s". That is the tolerated ambiguity described in P5.
#       step_verify_nodes_run_approved_image is what settles it.

set -euo pipefail

# Captured before parsing consumes it, so the log records how the run started.
INVOCATION=("$0" "$@")

# ===================================================================
# The procedure
# ===================================================================
# ALL_STEPS defines the order. STEP_DOC gives each step one line, which
# --list-steps prints. Keep both in sync; they are the documentation.
# ===================================================================
ALL_STEPS=(
    step_disable_mco_boot_image_management
    step_check_upgrade_preconditions
    step_approve_new_os_image
    step_deploy_test_workload
    step_pause_machine_config_pool
    step_start_cluster_upgrade
    step_wait_for_cluster_upgrade
    step_reassert_mco_boot_image_management
    step_set_os_image_url
    step_point_machineset_at_new_vhd
    step_resume_machine_config_pool
    step_wait_for_node_rollout
    step_verify_nodes_run_approved_image
    step_verify_test_workload
    step_delete_test_workload
)

declare -A STEP_DOC=(
    [step_disable_mco_boot_image_management]="Stop the MCO from managing the confidential boot image"
    [step_check_upgrade_preconditions]="Switch channel, then confirm the cluster will accept the upgrade"
    [step_deploy_test_workload]="Deploy a workload on the confidential nodes that must survive"
    [step_pause_machine_config_pool]="Pause the confidential pool so its nodes hold still"
    [step_approve_new_os_image]="Have Trustee approve the new OS image, before any node boots it"
    [step_start_cluster_upgrade]="Start the OCP upgrade. Nothing may refuse it by now"
    [step_wait_for_cluster_upgrade]="Wait for the control plane and the MCO, before the OS image moves"
    [step_set_os_image_url]="Point the confidential pool at the new OS image"
    [step_resume_machine_config_pool]="Resume the pool, which reboots the confidential nodes"
    [step_wait_for_node_rollout]="Wait for the pool to finish rebooting its nodes"
    [step_verify_nodes_run_approved_image]="Prove each node applied the approved image"
    [step_reassert_mco_boot_image_management]="Re-assert the opt-out that the new MCO may have undone"
    [step_point_machineset_at_new_vhd]="Point the machineset at the new VHD, so new machines boot it"
    [step_verify_test_workload]="Prove the workload survived the upgrade"
    [step_delete_test_workload]="Remove the test workload"
)

usage() {
    cat <<EOF
Usage: $0 [options]

Required:
  --target-version <ver>       OCP version to upgrade to (e.g. 4.22.22)
  --approved-image <ref>       New bootable container image with sha256 digest
                               e.g. quay.io/<user>/rhcos-confidential@sha256:<digest>
                               Get it with: skopeo inspect docker://< image>:<tag> --format '{{.Digest}}'

Optional:
  --channel <channel>          Switch to this update channel before the upgrade
                               (e.g. stable-4.22). A minor upgrade needs it: the
                               target is not recommended in the current channel.
                               Omit it for a z-stream upgrade.
  --allow-warnings             Add --allow-upgrade-with-warnings to oc adm upgrade.
                               A minor upgrade refuses to start while any operator
                               reports Upgradeable=False.
  --vhd-resource-id <id>       Azure VHD resource ID that matches --approved-image.
                               The machineset points at it after the upgrade, so
                               new machines boot the new image directly. Running
                               nodes do not change. Omit it to keep the old VHD.
  --machineset-name <name>     Machineset name (default: conf-workers, must match the confidential MachineSet)
  --exclude-label <key>        Label key that keeps the MCO boot image
                               controller away from the confidential
                               machineset (default: custom-boot-image).
                               The install tooling chose this key. Read the
                               one this cluster already excludes on with:
                                 oc get machineconfigurations.operator.openshift.io cluster -o jsonpath='{.spec.managedBootImages.machineManagers[?(@.resource=="machinesets")].selection.partial.machineResourceSelector.matchExpressions[*].key}'
                               That prints every excluded key. Pass the one
                               your machineset carries, which you can list
                               with:
                                 oc get machineset <name> -n openshift-machine-api -o jsonpath='{.metadata.labels}'
                               An empty first result means nothing is excluded
                               yet, so the default is correct.
  --namespace <ns>             Operator namespace (default: trusted-execution-clusters)
  --timeout <duration>         Timeout for waits (default: 90m)

Procedure control:
  --list-steps                 Print the procedure and exit. Touches no cluster.
  --start-at-step <name>       Resume a failed run from this step onwards.
  --skip <name>                Skip one step. Repeatable.
  --log-file <path>            Append a timestamped copy of all output, both
                               stdout and stderr, to this file. The terminal
                               still shows everything. Appends, so repeated
                               runs build one record of the investigation.
  -h, --help                   Show this help

  Resuming and skipping break the guarantees the step order provides. Use them
  to recover a run, not to shorten one.
EOF
    exit 1
}

list_steps() {
    local i=1 step
    echo "Upgrade procedure for a cluster with confidential workers:"
    echo ""
    for step in "${ALL_STEPS[@]}"; do
        printf '  %2d. %-42s %s\n' "${i}" "${step}" "${STEP_DOC[${step}]}"
        i=$((i + 1))
    done
    echo ""
    echo "docs/azure-openshift-upgrade.md explains each step and its manual commands."
    exit 0
}

# === Defaults ===
TARGET_OCP_VERSION=""
APPROVED_IMAGE=""
MACHINESET_NAME="conf-workers"
NAMESPACE="trusted-execution-clusters"
TIMEOUT="90m"
CHANNEL=""
ALLOW_UPGRADE_WARNINGS=false
VHD_RESOURCE_ID=""
# Must match the key the install tooling applied, or the selector excludes one
# key while the machineset carries another and the MCO keeps managing it.
BOOT_IMAGE_EXCLUDE_LABEL="custom-boot-image"
START_AT_STEP=""
LIST_STEPS=false
LOG_FILE=""
declare -A SKIP_STEPS=()

while [[ $# -gt 0 ]]; do
    case $1 in
        --target-version)   TARGET_OCP_VERSION="$2"; shift 2 ;;
        --approved-image)   APPROVED_IMAGE="$2"; shift 2 ;;
        --machineset-name)  MACHINESET_NAME="$2"; shift 2 ;;
        --exclude-label)    BOOT_IMAGE_EXCLUDE_LABEL="$2"; shift 2 ;;
        --namespace)        NAMESPACE="$2"; shift 2 ;;
        --timeout)          TIMEOUT="$2"; shift 2 ;;
        --channel)          CHANNEL="$2"; shift 2 ;;
        --allow-warnings)   ALLOW_UPGRADE_WARNINGS=true; shift ;;
        --vhd-resource-id)  VHD_RESOURCE_ID="$2"; shift 2 ;;
        --start-at-step)    START_AT_STEP="$2"; shift 2 ;;
        --skip)             SKIP_STEPS["$2"]=1; shift 2 ;;
        --list-steps)       LIST_STEPS=true; shift ;;
        --log-file)         LOG_FILE="$2"; shift 2 ;;
        -h|--help)          usage ;;
        *)                  echo "Unknown option: $1"; usage ;;
    esac
done

[[ "${LIST_STEPS}" == "true" ]] && list_steps

# Copy every line to the log file, with a timestamp. A run takes hours, so
# knowing when each step started is most of the value. printf %()T is a bash
# builtin, so this costs no process per line.
log_filter() {
    local line
    while IFS= read -r line; do
        printf '%s\n' "${line}"
        printf '%(%Y-%m-%d %H:%M:%S)T %s\n' -1 "${line}" >>"${LOG_FILE}"
    done
}

# Starts before validation, so a rejected argument is recorded too. Checks
# the path now rather than failing hours into a run.
start_logging() {
    local dir
    dir=$(dirname "${LOG_FILE}")
    if [[ ! -d "${dir}" ]]; then
        echo "Error: directory '${dir}' does not exist" >&2
        exit 1
    fi
    if ! : >>"${LOG_FILE}"; then
        echo "Error: cannot write to '${LOG_FILE}'" >&2
        exit 1
    fi

    exec > >(log_filter) 2>&1
    LOG_FILTER_PID=$!
    # Close the pipe and let the filter drain, or the last lines are lost.
    trap 'exec 1>&- 2>&-; wait "${LOG_FILTER_PID}" 2>/dev/null || true' EXIT

    printf '=== %(%Y-%m-%d %H:%M:%S %Z)T ===\n' -1
    printf 'invocation:'
    printf ' %q' "${INVOCATION[@]}"
    printf '\n'
}

[[ -n "${LOG_FILE}" ]] && start_logging

for var in TARGET_OCP_VERSION APPROVED_IMAGE; do
    if [[ -z "${!var}" ]]; then
        echo "Error: --$(echo $var | tr '[:upper:]' '[:lower:]' | tr '_' '-') is required"
        usage
    fi
done

# A tag breaks attestation in a way that only surfaces at node boot. The
# operator computes PCR values from whatever the tag resolves to, and the VHD
# measures a different build.
if [[ "${APPROVED_IMAGE}" != *@sha256:* ]]; then
    echo "Error: --approved-image must name a sha256 digest, not a tag." >&2
    echo "  Get it with: skopeo inspect docker://<image>:<tag> --format '{{.Digest}}'" >&2
    exit 1
fi

# Only a Shared Image Gallery image version carries the
# SecurityType=ConfidentialVmSupported feature a ConfidentialVM needs.
# load-image-azure.sh sets that feature on the gallery image *definition*; the
# managed image it builds on the way is an intermediate. The two resource IDs
# look alike, and the wrong one is accepted by every call this script makes.
# It fails later, when a machine is created, which can be hours or days after
# this script reports success.
if [[ -n "${VHD_RESOURCE_ID}" &&
      ! "${VHD_RESOURCE_ID}" =~ /galleries/[^/]+/images/[^/]+/versions/[^/]+$ ]]; then
    echo "Error: --vhd-resource-id must name a gallery image version." >&2
    echo "  Expected .../Microsoft.Compute/galleries/<gallery>/images/<definition>/versions/<version>" >&2
    echo "  Got      ${VHD_RESOURCE_ID}" >&2
    echo "  Ask Azure for it rather than assembling it by hand:" >&2
    echo "    az sig image-version show -g <rg> -r <gallery> \\" >&2
    echo "      -i <definition> -e <version> --query id -o tsv" >&2
    echo "  This checks the shape only. It cannot tell whether the image is" >&2
    echo "  replicated to the cluster's region, which fails the same way." >&2
    exit 1
fi

# Catch a typo before it silently skips most of the procedure.
step_exists() {
    local step
    for step in "${ALL_STEPS[@]}"; do
        [[ ${step} == "$1" ]] && return 0
    done
    return 1
}

for name in "${START_AT_STEP}" "${!SKIP_STEPS[@]}"; do
    if [[ -n ${name} ]] && ! step_exists "${name}"; then
        echo "Error: no step named '${name}'. Run --list-steps for the procedure." >&2
        exit 1
    fi
done

MACHINECONFIG_NAME="99-${MACHINESET_NAME}"
MACHINE_API_NS="openshift-machine-api"
POOL="${MACHINESET_NAME}"
# BOOT_IMAGE_EXCLUDE_LABEL is set with the other defaults, so --exclude-label
# can override it. This one is the API resource name: there is exactly one per
# cluster, so it stays fixed.
MACHINE_CONFIGURATION="machineconfigurations.operator.openshift.io"
WORKLOAD="confidential-hello"
APPROVED_IMAGE_NAME="coreos-upgraded-${TARGET_OCP_VERSION}"
POLL_INTERVAL=30

require_cmds() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "${cmd}" &>/dev/null || missing+=("${cmd}")
    done
    if (( ${#missing[@]} )); then
        echo "Error: required command(s) not found: ${missing[*]}." >&2
        echo "  Install them and put them on PATH." >&2
        exit 1
    fi
}

require_cmds oc jq

# ===================================================================
# Helpers
# ===================================================================

# Convert an oc-style duration (90m, 2h, 30s) to seconds.
duration_to_seconds() {
    if [[ ! "$1" =~ ^([0-9]+)([smh])$ ]]; then
        echo "Error: cannot parse duration '$1'. Use one unit, for example 90m." >&2
        return 1
    fi
    local value=${BASH_REMATCH[1]} unit=${BASH_REMATCH[2]}
    case "${unit}" in
        s) echo "${value}" ;;
        m) echo $(( value * 60 )) ;;
        h) echo $(( value * 3600 )) ;;
    esac
}

TIMEOUT_SECONDS=$(duration_to_seconds "${TIMEOUT}")

# The CVO refreshes its recommendations some seconds after a channel change.
# No single wait may outlast the timeout the caller asked for.
CHANNEL_POLL_TIMEOUT=$(( TIMEOUT_SECONDS < 600 ? TIMEOUT_SECONDS : 600 ))

# A channel switch does not update ClusterVersion status at once. Until the
# CVO re-evaluates, availableUpdates still describes the old channel, or is
# empty. Neither is an answer. Ignore both for this long after a switch.
# Kept well under the poll timeout so the grace period cannot consume it.
CHANNEL_SWITCH_GRACE=$(( TIMEOUT_SECONDS / 3 < 90 ? TIMEOUT_SECONDS / 3 : 90 ))
# Set by check_target_is_reachable once the channel actually changes.
CHANNEL_GRACE_DEADLINE=0

# Call a predicate until it succeeds. Stop at the timeout. The predicate
# reports its own progress, so this prints nothing per attempt.
poll_until() {
    local description=$1 timeout_s=$2
    shift 2
    local deadline=$(( SECONDS + timeout_s )) rc
    while true; do
        rc=0
        "$@" || rc=$?
        if (( rc == 0 )); then
            break
        fi
        # A predicate returns 2 when it knows that waiting cannot help. Stop
        # at once instead of retrying a condition that will not change.
        if (( rc == 2 )); then
            return 1
        fi
        if (( SECONDS >= deadline )); then
            echo "Error: timed out after ${timeout_s}s waiting for ${description}" >&2
            return 1
        fi
        sleep "${POLL_INTERVAL}"
    done
    echo "  ${description}: done"
}

# Read one value per line into the named variables, in order.
#
# Not `IFS=$'\t' read a b c`. Tab is IFS whitespace, so bash collapses runs of
# it and ignores a leading one. A single empty field therefore shifts every
# later field silently. One value per line has no such edge case, and jq
# already strips newlines from any field that could contain them.
read_lines() {
    local __name
    for __name in "$@"; do
        read -r "${__name?}" || return 1
    done
}

# ---------------------------------------------------------------------------
# MCO boot image management
# See P1 and P3 in the header for what these configure.
# ---------------------------------------------------------------------------

# Label an existing machineset so the boot image controller skips it.
# Done *before* the Partial selector is applied: the other way round would
# briefly place the machineset under MCO management.
label_machineset() {
    if ! oc get machineset "${MACHINESET_NAME}" -n "${MACHINE_API_NS}" &>/dev/null; then
        echo "  Warning: machineset '${MACHINESET_NAME}' not found in ${MACHINE_API_NS}, cannot label it" >&2
        return 0
    fi
    oc label machineset "${MACHINESET_NAME}" -n "${MACHINE_API_NS}" \
        --overwrite "${BOOT_IMAGE_EXCLUDE_LABEL}=true"
}

# Exclude labelled machinesets from MCO-managed boot image updates. (P1)
configure_managed_boot_images() {
    local existing patch out mode

    # Keep any machineManagers entry for other resources (e.g.
    # controlplanemachinesets) and only replace the machinesets one: a merge
    # patch overwrites the whole list.
    existing=$(oc get "${MACHINE_CONFIGURATION}" cluster -o json |
        jq -c '.spec.managedBootImages.machineManagers // []')

    patch=$(jq -nc --argjson existing "${existing}" --arg label "${BOOT_IMAGE_EXCLUDE_LABEL}" '
      {
        spec: {
          managedBootImages: {
            machineManagers: (
              [ $existing[]
                | select((.resource != "machinesets") or (.apiGroup != "machine.openshift.io")) ]
              + [ {
                    resource: "machinesets",
                    apiGroup: "machine.openshift.io",
                    selection: {
                      mode: "Partial",
                      partial: {
                        machineResourceSelector: {
                          matchExpressions: [ { key: $label, operator: "DoesNotExist" } ]
                        }
                      }
                    }
                  } ]
            )
          }
        }
      }')

    if ! out=$(oc patch "${MACHINE_CONFIGURATION}" cluster --type=merge -p "${patch}" 2>&1); then
        # On platforms the boot image controller does not support, the
        # managed-bootimages-platform-check ValidatingAdmissionPolicy rejects
        # the patch. Nothing updates boot images there, so this is harmless.
        if grep -qi 'only supported on these platforms' <<<"${out}"; then
            echo "  Boot image updates are not supported on this platform - nothing to opt out of."
            echo "    ${out}"
            return 0
        fi
        echo "  Error: failed to patch managedBootImages: ${out}" >&2
        return 1
    fi

    mode=$(oc get "${MACHINE_CONFIGURATION}" cluster \
        -o jsonpath="{.spec.managedBootImages.machineManagers[?(@.resource=='machinesets')].selection.mode}")
    if [[ "${mode}" != "Partial" ]]; then
        echo "  Error: managedBootImages selection mode is '${mode:-<empty>}', expected 'Partial'" >&2
        return 1
    fi
    echo "  managedBootImages: machinesets labelled '${BOOT_IMAGE_EXCLUDE_LABEL}' are excluded from boot image updates"
}

# Disable boot image skew enforcement. Cluster-wide: the custom RHCOS image
# carries a version the MCO cannot compare against the cluster version. (P3)
configure_boot_image_skew_enforcement() {
    local supported mode status_mode

    supported=$(oc get crd "${MACHINE_CONFIGURATION}" -o json 2>/dev/null |
        jq -r '[ .spec.versions[]
                 | select(.name == "v1")
                 | (.schema.openAPIV3Schema.properties.spec.properties // {})
                 | has("bootImageSkewEnforcement") ] | any' || true)

    if [[ "${supported}" != "true" ]]; then
        # Older clusters prune the unknown field without error, so patching
        # would silently do nothing. Nothing enforces skew there either.
        echo "  bootImageSkewEnforcement is not present in this cluster's API - skipping (no skew enforcement to disable)."
        return 0
    fi

    oc patch "${MACHINE_CONFIGURATION}" cluster --type=merge \
        -p '{"spec":{"bootImageSkewEnforcement":{"mode":"None"}}}'

    mode=$(oc get "${MACHINE_CONFIGURATION}" cluster \
        -o jsonpath='{.spec.bootImageSkewEnforcement.mode}')
    if [[ "${mode}" != "None" ]]; then
        echo "  Error: spec.bootImageSkewEnforcement.mode is '${mode:-<empty>}', expected 'None'" >&2
        return 1
    fi
    echo "  bootImageSkewEnforcement: disabled (mode=None)"

    # The MCO mirrors the accepted config into status; wait briefly so a
    # rejected value does not go unnoticed.
    status_mode=""
    for _ in $(seq 1 12); do
        status_mode=$(oc get "${MACHINE_CONFIGURATION}" cluster \
            -o jsonpath='{.status.bootImageSkewEnforcementStatus.mode}' 2>/dev/null || true)
        if [[ "${status_mode}" == "None" ]]; then
            break
        fi
        sleep 5
    done
    if [[ "${status_mode}" == "None" ]]; then
        echo "  MCO acknowledged skew enforcement mode None"
    else
        echo "  Warning: status.bootImageSkewEnforcementStatus.mode is '${status_mode:-<empty>}', expected 'None'" >&2
    fi
    echo "  Note: skew enforcement is cluster-wide; the MCCBootImageSkewEnforcementNone alert is expected to fire."
}

configure_boot_image_management() {
    echo ""
    echo "=== Configuring MCO boot image management ==="
    if ! oc get "${MACHINE_CONFIGURATION}" cluster &>/dev/null; then
        echo "  Error: cannot read ${MACHINE_CONFIGURATION}/cluster" >&2
        echo "  Check that you are connected to a cluster with: oc whoami" >&2
        return 1
    fi
    label_machineset
    configure_managed_boot_images
    configure_boot_image_skew_enforcement
}

# Returns 0 when the channel offers the target.
# Returns 2 when waiting cannot help, so poll_until stops at once.
# Returns 1 only while the answer is still genuinely unknown.
#
# The earlier version was silent and retried every case for ten minutes. A
# wrong target version then looked exactly like a hang, and a real run was
# killed because of it. Two cases are now decided immediately: the channel
# published a list without the target, or the CVO cannot read the channel at
# all. Neither improves by waiting.
target_is_recommended() {
    local available retrieved message
    if ! read_lines available retrieved message < <(
        oc get clusterversion version -o json |
          jq -r '([ .status.conditions[]? | select(.type == "RetrievedUpdates") ]
                  | first // {}) as $r
                 | [ ([ (.status.availableUpdates // [])[].version ] | join(" ")),
                     ($r.status // "Unknown"),
                     (($r.message // "") | gsub("\n"; " ")) ]
                 | .[]'); then
        echo "  cannot read the cluster version yet"
        return 1
    fi

    if [[ " ${available} " == *" ${TARGET_OCP_VERSION} "* ]]; then
        return 0
    fi

    # Right after a switch, status still describes the old channel. Decide
    # nothing until the CVO has had time to re-evaluate.
    if (( SECONDS < CHANNEL_GRACE_DEADLINE )); then
        echo "  waiting for the CVO to re-evaluate ${CHANNEL}"
        return 1
    fi

    if [[ -n "${available}" ]]; then
        echo "  this channel offers: ${available}"
        echo "  it does not offer ${TARGET_OCP_VERSION}, and waiting will not change that"
        return 2
    fi

    if [[ "${retrieved}" == "False" ]]; then
        echo "  the CVO cannot retrieve updates for this channel: ${message}"
        return 2
    fi

    # Retrieved successfully, and the list is empty. The channel exists and
    # offers no update from this version. Polling cannot change that, and the
    # old code waited out the whole timeout here.
    if [[ "${retrieved}" == "True" ]]; then
        echo "  the CVO read this channel. It offers no update from the current version."
        return 2
    fi

    echo "  the channel has published no updates yet, waiting"
    return 1
}

# A version check, not a condition check. Conditions pass at once: no operator
# has started to progress in the first seconds after oc adm upgrade.
# Check the read itself too. The API server restarts during the upgrade, and
# errexit does not apply inside a predicate that until calls. An empty result
# from a failed read would otherwise look like success.
upgrade_is_complete() {
    local status history message
    if ! status=$(oc get clusterversion version -o json | jq -r '
        { h: (.status.history[0] | "\(.version) \(.state)"),
          m: ([ .status.conditions[]? | select(.type == "Progressing") | .message ]
              | first // "" | gsub("\n"; " ")) }
        | "\(.h)|\(.m)"'); then
        echo "  cannot read the cluster version yet"
        return 1
    fi
    history=${status%%|*}
    message=${status#*|}
    if [[ "${history}" == "${TARGET_OCP_VERSION} Completed" ]]; then
        return 0
    fi
    echo "  ${history} | ${message}"
    return 1
}

# ===================================================================
# The steps, in procedure order
# ===================================================================

# Asserted here and not only at install time. The upgrade is when P1 and P3
# actually bite. This script also runs against clusters whose machineset was
# created without the exclusion label (e.g. older install tooling). Idempotent.
step_disable_mco_boot_image_management() {
    configure_boot_image_management
}

# Everything that can refuse this upgrade is checked here, before any later
# step changes the cluster. A failure after this point leaves a paused pool
# and an unused ApprovedImage behind, which is exactly how a real run once
# ended.
#
# This step runs after the boot image step on purpose, so the MCO's own
# Upgradeable=False from P3 is already cleared.
step_check_upgrade_preconditions() {
    check_cluster_is_upgradeable
    check_target_is_reachable
}

# The CVO gates a minor upgrade behind an administrator acknowledgement of the
# APIs that the new Kubernetes release removes. It reports the gate as
# Upgradeable=False with reason AdminAckRequired, and oc adm upgrade then
# refuses to start.
check_cluster_is_upgradeable() {
    local status reason message
    read_lines status reason message < <(
        oc get clusterversion version -o json |
          jq -r '[ .status.conditions[]? | select(.type == "Upgradeable") ] | first // {}
                 | [ (.status // "Unknown"),
                     (.reason // ""),
                     ((.message // "") | gsub("\n"; " ")) ]
                 | .[]') || true

    # A missing condition yields "Unknown" above, so an empty status means the
    # read itself failed. errexit does not reach inside a process
    # substitution, and read still succeeds on no input.
    if [[ -z "${status}" ]]; then
        echo "Error: cannot read the Upgradeable condition from clusterversion" >&2
        return 1
    fi

    if [[ "${status}" != "False" ]]; then
        echo "  Upgradeable=${status}"
        return 0
    fi

    echo "  Upgradeable=False (${reason}): ${message}"

    if [[ "${reason}" == *AdminAck* || "${message}" == *admin-acks* ]]; then
        echo "Error: the cluster needs an administrator acknowledgement first." >&2
        echo "  The message above names the key. Acknowledge it with:" >&2
        echo "    oc -n openshift-config patch cm admin-acks --type=merge \\" >&2
        echo "      -p '{\"data\":{\"<ack-key>\":\"true\"}}'" >&2
        echo "  Then run this script again. Do not bypass this gate." >&2
        return 1
    fi

    if [[ "${ALLOW_UPGRADE_WARNINGS}" != "true" ]]; then
        echo "Error: oc adm upgrade refuses a minor upgrade while Upgradeable=False." >&2
        echo "  Clear the condition above, or pass --allow-warnings to override it." >&2
        return 1
    fi

    echo "  --allow-warnings given, continuing."
}

# oc adm upgrade --to only accepts a version the current channel recommends.
# A minor upgrade therefore needs the new minor release's channel first.
#
# This runs inside the precondition step, not beside oc adm upgrade. By the
# time the upgrade starts, the pool is paused and an ApprovedImage exists. A
# target that never becomes recommended would strand the pool, which is how a
# real run once ended. Switching a channel is reversible. Leaving a pool
# paused is the failure that costs a cluster.
check_target_is_reachable() {
    if [[ -n "${CHANNEL}" ]]; then
        echo "  switching to update channel ${CHANNEL}..."
        oc adm upgrade channel --allow-explicit-channel "${CHANNEL}"
        CHANNEL_GRACE_DEADLINE=$(( SECONDS + CHANNEL_SWITCH_GRACE ))
    fi

    if ! poll_until "${TARGET_OCP_VERSION} in the recommended updates" \
        "${CHANNEL_POLL_TIMEOUT}" target_is_recommended; then
        echo "Error: ${TARGET_OCP_VERSION} is not a recommended update." >&2
        echo "  Check the channel with: oc adm upgrade" >&2
        echo "  A version listed only under conditional updates does not count." >&2
        if [[ -z "${CHANNEL}" ]]; then
            echo "  A minor upgrade needs --channel for the new release." >&2
        fi
        return 1
    fi
}

# The point of the whole exercise: a real workload on confidential nodes must
# keep running across the upgrade.
step_deploy_test_workload() {
    oc delete "deployment/${WORKLOAD}" -n "${NAMESPACE}" --ignore-not-found --wait
    oc create -n "${NAMESPACE}" -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${WORKLOAD}
  labels:
    app: ${WORKLOAD}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${WORKLOAD}
  template:
    metadata:
      labels:
        app: ${WORKLOAD}
    spec:
      nodeSelector:
        node-role.kubernetes.io/${MACHINESET_NAME}: ""
      containers:
      - name: hello
        image: quay.io/openshifttest/hello-openshift:1.2.0
        ports:
        - containerPort: 8080
EOF
    oc rollout status "deployment/${WORKLOAD}" -n "${NAMESPACE}" --timeout=120s
}

# Settle before pausing. A pause does not abort an update already in flight:
# the MCD finishes the node it holds, and that includes a reboot.
#
# A pool that a failed run left paused never reaches Updated=True. Real oc
# blocks for the whole timeout. Say so, rather than letting an operator stare
# at a silent 90 minute wait.
step_pause_machine_config_pool() {
    echo "  waiting for MachineConfigPool ${POOL} to settle..."
    if ! oc wait machineconfigpool "${POOL}" \
        --for=condition=Updated=True --timeout="${TIMEOUT}"; then
        echo "Error: MachineConfigPool ${POOL} never reached Updated=True." >&2
        echo "  A pool left paused by an earlier run reports Updated=False and" >&2
        echo "  Updating=False. Check it with: oc get mcp ${POOL}" >&2
        echo "  Finish or roll back that run before you start this one." >&2
        return 1
    fi
    oc patch machineconfigpool "${POOL}" --type merge -p '{"spec":{"paused": true}}'
}

# Must complete before any node reboots into the new image. Otherwise
# attestation fails, because Trustee does not hold the new PCR values.
#
# That is the only ordering constraint: approval is a precondition of the
# reboot, not a stage of the upgrade. It can equally be done days earlier, for
# every image at once. It runs here, before the pool is paused, because it
# takes minutes and can fail. A failure before the pause strands nothing.
#
# The delete handles P4.
step_approve_new_os_image() {
    echo "  removing any previous ApprovedImage and its compute-pcrs job..."
    oc delete approvedimage "${APPROVED_IMAGE_NAME}" -n "${NAMESPACE}" \
      --ignore-not-found --cascade=foreground --wait --timeout=5m

    oc create -f - <<EOF
apiVersion: trusted-execution-clusters.io/v1alpha1
kind: ApprovedImage
metadata:
  name: ${APPROVED_IMAGE_NAME}
  namespace: ${NAMESPACE}
spec:
  image: ${APPROVED_IMAGE}
EOF
    echo "  waiting for PCR values to be computed and synced to KBS..."
    oc wait approvedimage "${APPROVED_IMAGE_NAME}" -n "${NAMESPACE}" \
      --for=condition=Committed=True --timeout=10m
}

# The channel switch and the recommendation check already happened in
# step_check_upgrade_preconditions. This step only commits.
step_start_cluster_upgrade() {
    local args=(--to="${TARGET_OCP_VERSION}")
    if [[ "${ALLOW_UPGRADE_WARNINGS}" == "true" ]]; then
        args+=(--allow-upgrade-with-warnings)
    fi
    oc adm upgrade "${args[@]}"
}

# The MCO must upgrade before the OS image does. See reason 2 in the header.
# The paused pool does not block this; the control plane and the standard
# worker pool upgrade normally.
step_wait_for_cluster_upgrade() {
    poll_until "clusterversion ${TARGET_OCP_VERSION} Completed" \
      "${TIMEOUT_SECONDS}" upgrade_is_complete
}

# Pairs with step_point_machineset_at_new_vhd, which follows immediately.
# osImageURL moves first on purpose: a machine created between the two boots
# the old image and is rebased forward to the new one. The reverse order would
# boot the new image and rebase it backwards.
step_set_os_image_url() {
    oc patch machineconfig "${MACHINECONFIG_NAME}" --type merge \
      -p "{\"spec\":{\"osImageURL\":\"${APPROVED_IMAGE}\"}}"
}

step_resume_machine_config_pool() {
    oc patch machineconfigpool "${POOL}" --type merge -p '{"spec":{"paused": false}}'
}

# P5. The first wait catches the pool noticing the new config. It can miss,
# either because the MCO is slow or because a re-run rendered nothing new. A
# miss is reported, not swallowed: the second wait would then pass on the
# previous rollout, and only step_verify_nodes_run_approved_image would catch
# it.
step_wait_for_node_rollout() {
    if ! oc wait machineconfigpool "${POOL}" \
        --for=condition=Updated=False --timeout=180s; then
        echo "  NOTE: the pool reported no pending change within 180s."
        echo "        Either the MCO was slow, or this run changed nothing."
        echo "        The next wait may therefore pass on the previous rollout."
        echo "        step_verify_nodes_run_approved_image is what settles it."
    fi
    oc wait machineconfigpool "${POOL}" \
      --for=condition=Updated=True --timeout="${TIMEOUT}"
}

# The pool conditions summarise the whole pool. This checks each node against
# the config it actually applied, and compares that config's osImageURL with
# the image this run approved. This is the real proof that the rollout
# happened and that the nodes attest against the right measurements.
step_verify_nodes_run_approved_image() {
    local nodes node state current os_image failed=0
    local annotations=.metadata.annotations.'machineconfiguration\.openshift\.io'

    nodes=$(oc get nodes -l "node-role.kubernetes.io/${MACHINESET_NAME}=" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
    if [[ -z "${nodes}" ]]; then
        echo "Error: no node carries the label node-role.kubernetes.io/${MACHINESET_NAME}" >&2
        return 1
    fi

    while read -r node; do
        state=$(oc get node "${node}" -o jsonpath="{${annotations}/state}")
        current=$(oc get node "${node}" -o jsonpath="{${annotations}/currentConfig}")
        os_image=$(oc get machineconfig "${current}" -o jsonpath='{.spec.osImageURL}')
        if [[ "${state}" == "Done" && "${os_image}" == "${APPROVED_IMAGE}" ]]; then
            echo "  ${node}: runs the approved image (${current})"
        else
            echo "  ${node}: state=${state}, config=${current}, osImageURL=${os_image}" >&2
            failed=1
        fi
    done <<< "${nodes}"

    if (( failed )); then
        echo "Error: at least one confidential node does not run the approved image" >&2
        return 1
    fi
}

# P2. Runs as soon as the cluster upgrade finishes, which is when the new MCO
# is in place and may have reapplied its defaults. It must also precede the
# VHD patch below, or a boot image controller that has taken the machineset
# back overwrites that patch.
step_reassert_mco_boot_image_management() {
    configure_boot_image_management
}

# Nothing else updates this boot image, because of the P1 opt-out. Runs after
# the opt-out is re-asserted, so a newer boot image controller cannot overwrite
# the patch.
#
# Runs immediately after step_set_os_image_url, and before the pool resumes.
# While osImageURL and the machineset image disagree, a machine created in
# that window boots one image and is rebased to the other, which replaces the
# custom initramfs. Keeping the two patches adjacent reduces that window from
# the length of the node rollout to a couple of seconds.
#
# Replace the whole image object. A merge patch
# would keep stale sibling keys, for example publisher or sku. JSON Patch "add"
# on an existing member replaces it.
step_point_machineset_at_new_vhd() {
    if [[ -z "${VHD_RESOURCE_ID}" ]]; then
        echo "  no --vhd-resource-id given. The machineset keeps its current VHD."
        echo "  New machines boot the old image, then the MCO rebases them."
        return 0
    fi

    local patch current
    patch=$(jq -nc --arg id "${VHD_RESOURCE_ID}" \
        '[{ op: "add",
            path: "/spec/template/spec/providerSpec/value/image",
            value: { resourceID: $id } }]')

    oc patch machineset "${MACHINESET_NAME}" -n "${MACHINE_API_NS}" \
        --type json -p "${patch}"

    current=$(oc get machineset "${MACHINESET_NAME}" -n "${MACHINE_API_NS}" \
        -o jsonpath='{.spec.template.spec.providerSpec.value.image.resourceID}')
    if [[ "${current}" != "${VHD_RESOURCE_ID}" ]]; then
        echo "Error: machineset image is '${current}', expected '${VHD_RESOURCE_ID}'" >&2
        return 1
    fi
    echo "  machineset VHD updated. Running nodes keep their current image."
}

step_verify_test_workload() {
    local pod response
    oc rollout status "deployment/${WORKLOAD}" -n "${NAMESPACE}" --timeout="${TIMEOUT}"
    # Filter on Running. The rollout leaves Terminating pods behind for a
    # while, and .items[0] would otherwise pick one of them.
    pod=$(oc get pods -n "${NAMESPACE}" -l "app=${WORKLOAD}" \
      --field-selector=status.phase=Running \
      -o jsonpath='{.items[0].metadata.name}')
    oc wait --for=condition=Ready "pod/${pod}" -n "${NAMESPACE}" --timeout=120s

    response=$(oc exec "${pod}" -n "${NAMESPACE}" -- curl -s http://localhost:8080)
    if [[ "${response}" != "Hello OpenShift!" ]]; then
        echo "Error: the test workload returned '${response}'" >&2
        return 1
    fi
    echo "  the workload survived the upgrade"
}

step_delete_test_workload() {
    oc delete "deployment/${WORKLOAD}" -n "${NAMESPACE}"
}

# ===================================================================
# Run the procedure
# ===================================================================
run_procedure() {
    local reached_start=true step index=0

    if [[ -n "${START_AT_STEP}" ]]; then
        reached_start=false
        echo "WARNING: resuming at ${START_AT_STEP}."
        echo "  Earlier steps are skipped. Their guarantees no longer hold."
    fi

    for step in "${ALL_STEPS[@]}"; do
        index=$((index + 1))
        if [[ "${reached_start}" == false ]]; then
            if [[ "${step}" == "${START_AT_STEP}" ]]; then
                reached_start=true
            else
                printf '\n--- [%2d/%d] %s: skipped, before --start-at-step\n' \
                    "${index}" "${#ALL_STEPS[@]}" "${step}"
                continue
            fi
        fi
        if [[ -n "${SKIP_STEPS[${step}]:-}" ]]; then
            printf '\n--- [%2d/%d] %s: skipped, --skip\n' \
                "${index}" "${#ALL_STEPS[@]}" "${step}"
            continue
        fi

        printf '\n=== [%2d/%d] %s ===\n%s\n' \
            "${index}" "${#ALL_STEPS[@]}" "${step}" "${STEP_DOC[${step}]}"
        "${step}"
    done
}

run_procedure

echo ""
echo "Upgrade to ${TARGET_OCP_VERSION} complete with custom OS image."
echo ""
echo "By hand, and not yet automated:"
echo "  1. Diff ${MACHINESET_NAME}-user-data-managed against its -cocl copy."
echo "     Three differences are expected. Rebuild the copy only on a fourth."
echo "     No upgrade has produced a fourth yet, including a major one."
echo "  2. Scale the machineset up by one. A node that boots, attests, and"
echo "     joins is the only proof that the copy still works."
echo ""
echo "docs/azure-openshift-upgrade.md covers both under 'After the upgrade'."
