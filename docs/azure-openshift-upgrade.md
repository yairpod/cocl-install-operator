# Upgrading OpenShift on a Cluster with Confidential Workers

This guide explains how to upgrade the OpenShift version of a cluster that already runs confidential workers. It covers z-stream, minor and major upgrades, and the order the steps must follow.

For upgrading the operator itself, see [Upgrading the Operator](https://github.com/trusted-execution-clusters/operator/blob/main/docs/usage/operator-upgrades.md) (upstream). For the initial deployment, see [Deploying Confidential Workers on Azure OpenShift](https://github.com/trusted-execution-clusters/operator/blob/main/docs/usage/azure-openshift-deployment.md).

## Automated alternative

| Script | Purpose |
|--------|---------|
| `Azure_OCP_cluster_upgrade.sh` | Runs every step in this guide, in order |

```sh
./Azure_OCP_cluster_upgrade.sh --list-steps
```

That prints the procedure and touches no cluster. The list is the authoritative copy of the step order; this guide explains what each step does and why.

| Flag | Use |
|------|-----|
| `--target-version <ver>` | OCP version to upgrade to. Required. |
| `--approved-image <ref>` | New bootable container image, with an `@sha256:` digest. Required. |
| `--vhd-resource-id <id>` | Gallery image version that matches `--approved-image` |
| `--list-steps` | Print the procedure and exit |
| `--start-at-step <name>` | Resume a failed run from this step onwards |
| `--skip <name>` | Skip one step, repeatable |
| `--log-file <path>` | Append a timestamped copy of all output |

Run `./Azure_OCP_cluster_upgrade.sh --help` for every flag.

> **Use `--log-file` on every real run.** An upgrade takes hours. The timestamps tell you how long each step took, which is the only way to learn where the time goes.

> **Resuming and skipping break the guarantees the step order provides.** Use them to recover a run, not to shorten one.

## Why this is not an ordinary upgrade

A confidential worker boots a custom RHCOS image. Its measurements must match what Trustee approved, or the node cannot unlock its root volume. Three consequences drive the whole order:

1. **Trustee must approve the new OS image before any node reboots into it.** Otherwise the node boots an image whose PCR values the key broker does not hold, attestation fails, and the disk stays locked.
2. **The MCO must finish upgrading before the OS image changes.** The OS image carries the kubelet binary. The MCO writes `kubelet.service` through the rendered MachineConfig. A 4.21 unit around a 4.22 binary kills the kubelet, because 4.22 dropped the `--pod-infra-container-image` flag the 4.21 unit passes. So the image version must match the MCO version.
3. **Nothing else may rewrite the boot image reference while this runs.**

Pausing the confidential MachineConfigPool across the cluster upgrade is how the second constraint is met. This is the EUS pattern. A paused pool does not block the CVO: the control plane and the standard worker pool upgrade normally, and the confidential pool catches up afterwards in a single reboot.

Two additional MCO mechanisms must be handled for confidential workers, and the upgrade is when they actually bite:

- **managedBootImages (boot image controller).** The MCO manages the boot image of every MachineSet it owns. Without an exclusion it would replace the custom VHD with stock RHCOS — new machines scaled up later would boot an image that cannot be attested. The controller can be disabled entirely, but the recommended configuration is to exclude only the confidential MachineSet with the label `custom-boot-image: "true"` and a `Partial` selector that matches every MachineSet *without* that label.
- **bootImageSkewEnforcement.** The MCO compares the OS version a node booted from against the cluster version and sets `Upgradeable=False` when the skew is too large, blocking minor upgrades. The custom image carries a version the MCO cannot reason about, and the switch is cluster-wide with no per-pool granularity, so it is disabled for the duration of the confidential pool's use. The `MCCBootImageSkewEnforcementNone` alert firing afterwards is expected.

## Prerequisites

### A matching image pair

You need two artifacts built from the **same** build:

- a bootable container image, referenced by `@sha256:` digest
- an Azure VHD produced from that container image, published as a **gallery image version**

Build both artifacts with the tooling in the [investigations](https://github.com/trusted-execution-clusters/investigations) repository, under `coreos/`. Use the same build for the container image you approve and for the gallery version you point the MachineSet at.

> **A tag is not acceptable.** The operator computes PCR values from whatever the tag resolved to when it pulled. If the VHD measures a different build, attestation fails at first boot and nothing before that point reports a problem.

> **The VHD must be a gallery image version, not a managed image.** Only a Shared Image Gallery image *definition* carries the `SecurityType=ConfidentialVmSupported` feature a ConfidentialVM needs. The two resource IDs look alike:
>
> ```
> wrong:  /resourceGroups/<rg>/providers/Microsoft.Compute/images/<name>
> right:  /resourceGroups/<rg>/providers/Microsoft.Compute/galleries/<gallery>/images/<definition>/versions/<version>
> ```
>
> Every call the upgrade makes accepts the wrong one. It fails only when a machine is created, which can be days later. Ask Azure for the ID rather than assembling it:
>
> ```sh
> az sig image-version show -g <rg> -r <gallery> -i <definition> -e <version> --query id -o tsv
> ```

> **The image must be replicated to the cluster's region.** Shape and replication are separate problems with the same symptom, a 404 at machine creation. Check both:
>
> ```sh
> oc get machineset <machineset> -n openshift-machine-api \
>     -o jsonpath='{.spec.template.spec.providerSpec.value.location}{"\n"}'
> az sig image-version show -g <rg> -r <gallery> -i <definition> -e <version> \
>     --query "{regions: publishingProfile.targetRegions[].name, state: provisioningState}"
> ```

### Reference values for the guest OS version

The operator approves an image only if it can compute its PCR values in a `compute-pcrs` Job. That requires MOK variables for the image's guest OS version (from `/etc/os-release`) to be present in the `compute-pcrs` image your operator is running.

Check what your installed operator supports before you build:

```sh
# Which compute-pcrs image your operator is using
oc get deployment trusted-cluster-operator -n <namespace> \
    -o jsonpath='{.spec.template.spec.containers[0].env}' | tr ',' '\n' | grep -i COMPUTE_PCRS

# Which OS versions that image supports
oc run rvcheck --rm -i --restart=Never -n <namespace> \
    --image=<that image> --command -- ls /reference-values/mok-variables
```

An image based on RHEL 9.8 will fail to be approved by an operator build that only ships variables up to RHEL 9.6; the next RHEL minor will fail against the current build in the same way.

If your OS version is not listed, build an image on an OS version your installed operator supports. The `rvcheck` command above prints that list. The operator release notes also record it.

Upgrading the operator to a newer release that ships newer reference values is the supported path for new OS versions. Rebuilding the operator image with a custom `reference-values` is only for advanced setups.

### A reachable target version

```sh
oc adm upgrade
```

This answers three things at once: whether the target is offered, whether the channel needs changing, and whether an administrator acknowledgement is outstanding.

> **A minor or major upgrade needs an admin ack.** The CVO gates it behind acknowledging the APIs the new Kubernetes release removes, and reports it as `Upgradeable=False` with reason `AdminAckRequired`. Acknowledge it before you start:
>
> ```sh
> oc -n openshift-config patch cm admin-acks --type=merge \
>     -p '{"data":{"<ack-key>":"true"}}'
> ```

> **A version listed only under conditional updates does not count.** The procedure accepts versions in `availableUpdates`. If your target appears only as a conditional update, decide deliberately whether to accept the stated risk, rather than discovering it mid-run.

### Time

Plan for a maintenance window. A measured z-stream run on a minimal cluster (3 master, 3 workers, 2 confidential workers) took **82 minutes**, with one reboot per confidential node. Plan for **90 minutes**. Minor and major upgrades take longer — allow **180 minutes or more** and scale with the number of nodes.

Time is spent mostly in two places:

- **Steps 6–7 — cluster upgrade.** The control plane and standard worker pool roll out while the confidential pool is paused. Larger clusters take longer.
- **Steps 11–12 — node rollout.** Each confidential node reboots once to apply the new OS image and rendered config.

Use `--log-file` on every real run. An upgrade takes hours and the script appends a timestamp per line, which helps to see which step consumed the window and to tune the timeout for the next run.

## The procedure

The section numbers match the step names in `--list-steps`. Run `./Azure_OCP_cluster_upgrade.sh --target-version <version> --approved-image <image> ...` to execute all steps, or run the `oc` commands below manually in the same order. For exact flags, timeouts, and error handling, see the script — the list order is authoritative.

### 1. Protect custom boot image (`step_disable_mco_boot_image_management`)

Keeps the MCO away from the confidential boot image. See [section 1 of the upstream deployment guide](https://github.com/trusted-execution-clusters/operator/blob/main/docs/usage/azure-openshift-deployment.md#1-configure-mco-boot-image-management) for what this configures and why.

This runs at upgrade time as well as install time, because the upgrade is when both settings actually bite: skew enforcement blocks minor upgrades, and the boot image controller would replace the custom VHD while the cluster rolls out. It is idempotent.

```sh
# Label the confidential MachineSet so the boot image controller skips it
oc label machineset <machineset> -n openshift-machine-api custom-boot-image=true --overwrite

# Exclude labelled MachineSets from managed boot image updates (Partial selector)
# The script builds a merge patch that preserves other resources (e.g. controlplanemachinesets).
# See Azure_OCP_cluster_upgrade.sh:configure_managed_boot_images for the exact jq.
oc patch machineconfigurations.operator.openshift.io cluster --type=merge -p \
  '{"spec":{"managedBootImages":{"machineManagers":[{"resource":"machinesets","apiGroup":"machine.openshift.io","selection":{"mode":"Partial","partial":{"machineResourceSelector":{"matchExpressions":[{"key":"custom-boot-image","operator":"DoesNotExist"}]}}}}]}}}'

# Disable boot image skew enforcement (cluster-wide)
oc patch machineconfigurations.operator.openshift.io cluster --type=merge \
  -p '{"spec":{"bootImageSkewEnforcement":{"mode":"None"}}}'
```

### 2. Check upgrade preconditions (`step_check_upgrade_preconditions`)

Everything that can refuse the upgrade is checked here, **before any later step changes the cluster**.

- reads the `Upgradeable` condition and stops on `AdminAckRequired`
- switches to `--channel` if one was given
- waits until the target appears in `availableUpdates`

> Preconditions run before pausing the pool or creating the ApprovedImage. A channel switch is reversible; a pool left paused without an upgrade path is not.

> **A channel switch does not update status at once.** Immediately afterwards, `availableUpdates` still describes the old channel, or is empty. The step ignores both for a grace period rather than acting on a stale answer.

> **An empty list is not always "wait longer".** With `RetrievedUpdates=True`, an empty `availableUpdates` is a final answer: the channel was read and offers no update from this version.

```sh
# Whether the cluster will accept a minor/major upgrade
oc get clusterversion version -o json | jq -r '.status.conditions[] | select(.type=="Upgradeable")'
# If Upgradeable=False with AdminAckRequired, acknowledge it first:
oc -n openshift-config patch cm admin-acks --type=merge -p '{"data":{"<ack-key>":"true"}}'

# For a minor upgrade, switch to the target channel
oc adm upgrade channel --allow-explicit-channel <channel>

# Verify the target is offered
oc adm upgrade
oc get clusterversion version -o jsonpath='{range .status.availableUpdates[*]}{.version}{"\n"}{end}'
```

### 3. Approve new OS image (`step_approve_new_os_image`)

Creates an `ApprovedImage` for the new OS image and waits for `Committed=True`. The operator computes PCR values in a Job and syncs them to KBS.

> A previous ApprovedImage and its Job are deleted first with `--cascade=foreground`, so a Job that outlives its owner does not block the retry.

> Approval must complete before any node boots the image, but is otherwise independent of the upgrade. It runs here because it takes minutes and can fail, and a failure before pausing the pool strands nothing.

```sh
oc delete approvedimage <name> -n <namespace> --ignore-not-found --cascade=foreground --wait --timeout=5m

oc apply -f - <<EOF
apiVersion: trusted-execution-clusters.io/v1alpha1
kind: ApprovedImage
metadata:
  name: <name>
  namespace: <namespace>
spec:
  image: <approved-image>@sha256:<digest>
EOF

oc wait approvedimage <name> -n <namespace> --for=condition=Committed=True --timeout=10m
```

### 4. Deploy test workload (`step_deploy_test_workload`)

Deploys a workload on the confidential nodes that must survive the upgrade. This is the point of the exercise: the cluster upgrading is not the same as the workloads surviving it.

```sh
oc create -n <namespace> -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: confidential-hello
  labels:
    app: confidential-hello
spec:
  replicas: 1
  selector:
    matchLabels:
      app: confidential-hello
  template:
    metadata:
      labels:
        app: confidential-hello
    spec:
      nodeSelector:
        node-role.kubernetes.io/<pool>: ""
      containers:
      - name: hello
        image: quay.io/openshifttest/hello-openshift:1.2.0
        ports:
        - containerPort: 8080
EOF

oc rollout status deployment/confidential-hello -n <namespace> --timeout=120s
```

### 5. Pause confidential MachineConfigPool (`step_pause_machine_config_pool`)

Waits for the pool to settle, then pauses it.

> **Settle before pausing.** A pause does not abort an update already in flight. The MCD finishes the node it holds, and that includes a reboot.

> **A pool left paused by a failed run never reaches `Updated=True`.** It reports `UPDATED=False` with `UPDATING=False`. Finish or roll back that run before starting a new one:
>
> ```sh
> oc get mcp <pool>
> oc patch machineconfigpool <pool> --type merge -p '{"spec":{"paused": false}}'
> ```

```sh
oc wait machineconfigpool <pool> --for=condition=Updated=True --timeout=<timeout>
oc patch machineconfigpool <pool> --type merge -p '{"spec":{"paused": true}}'
```

### 6. Start cluster upgrade (`step_start_cluster_upgrade`)

Runs `oc adm upgrade --to=<version>`. The channel switch and the reachability check already happened in step 2, so nothing should refuse it by now.

```sh
oc adm upgrade --to=<version>
# For a minor upgrade with Upgradeable=False still present, add:
# oc adm upgrade --to=<version> --allow-upgrade-with-warnings
```

### 7. Wait for cluster upgrade (`step_wait_for_cluster_upgrade`)

Polls `clusterversion` until the target reports `Completed`. The paused pool does not block this.

```sh
oc get clusterversion version -o jsonpath='{.status.history[0].version} {.status.history[0].state}{"\n"}'
# Poll until it shows: <target-version> Completed
```

> **Expect `watch ended with error` during this step.** See [Expected noise](#expected-noise).

### 8. Reassert boot image protection (`step_reassert_mco_boot_image_management`)

Repeats step 1, now that the new MCO is in place and may have reapplied its own defaults.

It runs here rather than at the end because the risk it guards against materialises during the cluster upgrade, and it must precede step 10: a boot image controller that has taken the machineset back would otherwise overwrite that patch.

```sh
# Same commands as step 1 — re-apply label and both MCO patches
oc label machineset <machineset> -n openshift-machine-api custom-boot-image=true --overwrite
oc patch machineconfigurations.operator.openshift.io cluster --type=merge -p \
  '{"spec":{"managedBootImages":{"machineManagers":[{"resource":"machinesets","apiGroup":"machine.openshift.io","selection":{"mode":"Partial","partial":{"machineResourceSelector":{"matchExpressions":[{"key":"custom-boot-image","operator":"DoesNotExist"}]}}}}]}}}'
oc patch machineconfigurations.operator.openshift.io cluster --type=merge \
  -p '{"spec":{"bootImageSkewEnforcement":{"mode":"None"}}}'
```

### 9. Point pool at new OS image (`step_set_os_image_url`)

Patches `osImageURL` on the pool's MachineConfig to the newly approved image. Nothing reboots yet, because the pool is still paused.

```sh
oc patch machineconfig 99-<pool> --type merge -p '{"spec":{"osImageURL":"<approved-image>@sha256:<digest>"}}'
```

### 10. Point MachineSet at new VHD (`step_point_machineset_at_new_vhd`)

Points the machineset at the new VHD, so machines created later boot the new image directly. Running nodes do not change.

The script skips this step when you omit `--vhd-resource-id`. New machines then boot the old image, and the MCO rebases them afterwards.

> **These two patches stay adjacent, and in this order.** While `osImageURL` and the machineset image disagree, a machine created in that window boots one image and is rebased to the other, which replaces the custom initramfs. `osImageURL` moves first on purpose: a machine created between the two boots the old image and is rebased forward to the new one, whereas the reverse order rebases it backwards.

```sh
oc patch machineset <machineset> -n openshift-machine-api --type json -p \
  '[{"op":"add","path":"/spec/template/spec/providerSpec/value/image","value":{"resourceID":"<gallery-image-version-id>"}}]'
# Verify
oc get machineset <machineset> -n openshift-machine-api -o jsonpath='{.spec.template.spec.providerSpec.value.image.resourceID}{"\n"}'
```

### 11. Resume MachineConfigPool (`step_resume_machine_config_pool`)

Unpauses the pool. The nodes now reboot once, applying the new rendered config and the new OS image together.

```sh
oc patch machineconfigpool <pool> --type merge -p '{"spec":{"paused": false}}'
```

> **Patch first, then resume.** The other order reboots every node twice.

### 12. Wait for node rollout (`step_wait_for_node_rollout`)

Waits for the pool to report the pending change, then to finish it.

```sh
oc wait machineconfigpool <pool> --for=condition=Updated=False --timeout=180s
oc wait machineconfigpool <pool> --for=condition=Updated=True --timeout=<timeout>
```

> **The first wait can miss.** A pool still reports `Updated=True` for several seconds after `osImageURL` changes, and a re-run with an unchanged image renders no new config at all. The next wait would then pass on the previous rollout — step 13 settles it.

> **Expect `watch ended with error` during this step as well.** See [Expected noise](#expected-noise).

### 13. Verify nodes run approved image (`step_verify_nodes_run_approved_image`)

Reads each node's `currentConfig` annotation and compares that MachineConfig's `osImageURL` with the approved image. This is the real proof that the rollout happened:

```sh
for n in $(oc get nodes -l node-role.kubernetes.io/<pool>= -o name); do
  cfg=$(oc get $n -o jsonpath='{.metadata.annotations.machineconfiguration\.openshift\.io/currentConfig}')
  echo "$n -> $(oc get mc $cfg -o jsonpath='{.spec.osImageURL}')"
done
```

### 14. Verify test workload (`step_verify_test_workload`)

Confirms the workload from step 4 still serves traffic.

```sh
oc rollout status deployment/confidential-hello -n <namespace> --timeout=<timeout>
pod=$(oc get pods -n <namespace> -l app=confidential-hello --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
oc wait --for=condition=Ready pod/$pod -n <namespace> --timeout=120s
oc exec $pod -n <namespace> -- curl -s http://localhost:8080
# Expected: Hello OpenShift!
```

### 15. Remove test workload (`step_delete_test_workload`)

Removes it.

```sh
oc delete deployment/confidential-hello -n <namespace>
```

## After the upgrade

### Check whether the ignition stub drifted

Until the operator owns the extended secret, confirm the copy still matches the stub it was derived from:

```sh
NS=openshift-machine-api
for s in <machineset>-user-data-managed <machineset>-user-data-managed-cocl; do
  oc get secret $s -n $NS -o jsonpath='{.data.userData}' | base64 -d | jq -S . > $s.json
done
diff <machineset>-user-data-managed.json <machineset>-user-data-managed-cocl.json
```

Expect exactly three differences: the register-server merge entry, the CA entry, and the ignition version. A fourth means the stub changed and the copy needs rebuilding.

> **`jq -S` is required.** Without it, key ordering produces differences that are not real.

Do not rebuild the copy on principle; rebuild it only when the diff shows a fourth difference.

### Prove a new machine still boots

The diff shows the copy did not change. It does not show that it still works.

```sh
oc scale machineset <machineset> -n openshift-machine-api --replicas=<n+1>
oc get machines -n openshift-machine-api \
    -l machine.openshift.io/cluster-api-machineset=<machineset> -w
```

A node that boots, attests and joins proves three things at once: the new VHD works as a ConfidentialVM, the gallery image ID is correct, and the ignition secret is still valid. Scale back afterwards.

> **Do this after every upgrade.** Each of those three fails only at machine creation. Without a deliberate scale-up you discover them when a node dies and its replacement never arrives.

## Expected noise

These look like failures and are not.

**`watch ended with error ... client connection lost`** from `oc wait`. The watch drops when the API server restarts, which a cluster upgrade guarantees. client-go relists and the wait completes normally. Confirmed on a real run: the warning appeared during the node rollout and the step finished without intervention. Do not kill the run over it.

**`MCCBootImageSkewEnforcementNone` firing.** The intended consequence of disabling skew enforcement, not a fault.

**`the pool reported no pending change within 180s`** in step 12. The tolerated ambiguity described there; step 13 settles it.

## Troubleshooting

### The run stopped and the pool is still paused

Any failure after step 5 leaves the pool paused. Nothing else is half-done if the failure came before step 6.

```sh
oc get mcp <pool>
oc patch machineconfigpool <pool> --type merge -p '{"spec":{"paused": false}}'
```

Then fix the cause and re-run, or resume with `--start-at-step`.

### Image approval fails

The operator reports approval failures on the ApprovedImage - read it first:

```sh
oc get approvedimage <name> -n <namespace> -o yaml | tail -20
```

If that does not explain the failure, inspect the `compute-pcrs` Job that measures the image, and its logs:

```sh
oc get jobs,pods -n <namespace>
oc logs job/<compute-pcrs-job> -n <namespace>
```

One cause the operator can report: the image's guest OS version has no reference values in the `compute-pcrs` image your operator is running. `compute-pcrs` exits with an error when it finds none. See [Reference values for the guest OS version](#reference-values-for-the-guest-os-version).

### The cluster upgrade will not start

Check the `Upgradeable` condition and the channel:

```sh
oc adm upgrade
oc get clusterversion version -o jsonpath='{range .status.conditions[?(@.type=="RetrievedUpdates")]}{.status} {.reason} {.message}{"\n"}{end}'
oc get clusterversion version -o jsonpath='{range .status.availableUpdates[*]}{.version}{"\n"}{end}'
```

`RetrievedUpdates=True` with an empty list means the channel offers no update from this version. Pick a different channel or a different target.

### A node did not take the new image

Step 13 reports which node and which config. A node stuck on the old image usually means the rollout did not actually happen, and step 12's first wait missed the change. Check the pool, then the node:

```sh
oc get mcp <pool>
oc describe node <node> | grep -i machineconfiguration
```

### A new machine never appears after a scale-up

Read the machine's `errorMessage`:

```sh
oc describe machine <machine> -n openshift-machine-api | tail -40
```

A message about the security type means the VHD is a managed image rather than a gallery image version. A 404 means the shape is wrong, or the image is not replicated to the cluster's region.
