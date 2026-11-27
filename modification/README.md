# Modify existing RHEL 8, 9 and 10 VMs for SSH over VSOCK

This walks the full modification flow on three throwaway VMs that stand in for a
customer's existing VMs. They start out plain: SSH key authentication, a pod
network interface, no vsock device and no vsock setup in the guest.

1. Create a temporary SSH key pair.
2. Create plain RHEL 8, 9 and 10 VMs.
3. Reach them with ordinary `virtctl ssh` over TCP.
4. Record what the VMs look like before the change.
5. `oc patch` the VMs to add `autoattachVSOCK: true`.
6. Check whether the device appeared, and whether the VM had to be restarted.
7. Prepare the guests for vsock, over the TCP session, without a reboot.
8. Reach the VMs over vsock.

The cluster-side change (5–6) comes first, the in-guest change (7) after it, so
the guest is set up on a VM that already has the device. The same steps work on
a real VM: skip 1–3 and use your own VM name and user.

> **The restart is required, for the device — not for the guest work.**
> `oc patch` alone only edits the VM template. On OpenShift Virtualization 5.1.0
> (nightly; see [Verified](#verified) for the exact build)
> it sets `RestartRequired=True`, leaves `.status.VSOCKCID` empty and does not
> change the running VMI at all: `autoattachVSOCK` never appears in the running
> VMI spec, so nothing is hot-plugged and nothing fails to be. The field is
> boot-time configuration, and KubeVirt's live hotplug covers disks and network
> interfaces, not vsock. One `virtctl restart` per VM follows in step 6a, and
> that is the **only** reboot in this flow. Everything in step 7 is done on the
> running VM: guest boot time was identical before and after it.
> This matches [`../README.md`](../README.md) and the `rhel9-existing` check in
> [`../test/verify-readme.sh`](../test/verify-readme.sh).
>
> Whether that restart *should* be required is tracked as
> [CNV-102413](https://redhat.atlassian.net/browse/CNV-102413). Until it is
> resolved, treat a restart per VM as part of the change.

## Before you start

Steps 1–3 of [`../README.md`](../README.md) have to be done once:

- the `VSOCK` feature gate is on (`../cluster/enable-vsock.sh`, cluster-admin),
- you have a `virtctl` with `--vsock`; this guide calls it `./virtctl-1.10`,
- you can use the vsock subresource (`../cluster/vsock-access-role.yaml`, or be cluster-admin).

On 4.20 and 5.0 the gate is off by default and needs the annotation. On 5.1 it
was already on with no annotation set, so `enable-vsock.sh` was not needed.
Check before turning anything on:

```bash
oc get kubevirt -n openshift-cnv kubevirt-kubevirt-hyperconverged \
  -o jsonpath='{.spec.configuration.developerConfiguration.featureGates}'
```

Run everything from the repository root with the namespace in `$NS`:

```bash
NS=<namespace>
```

## Files

```
modification/vms/rhel8-plain.yaml      plain RHEL 8 VM, no vsock, no guest setup
modification/vms/rhel9-plain.yaml      plain RHEL 9 VM, no vsock, no guest setup
modification/vms/rhel10-plain.yaml     plain RHEL 10 VM, no vsock, no guest setup
modification/check-vsock-state.sh      read-only state report, run it at every step
```

The guest files used in step 7 are the ones already in
[`../guest/rhel8-rhel9/`](../guest/rhel8-rhel9/).

## 1. Create a temporary SSH key pair

```bash
ssh-keygen -t ed25519 -f ~/.ssh/vsock_mod -N '' -C vsock-modification
KEY=$(cat ~/.ssh/vsock_mod.pub)
```

Unlike `../vms/*.yaml`, these manifests carry no other cloud-init payload, so a
4096-bit RSA key would fit too. ed25519 keeps it consistent with the rest of the
repository.

## 2. Create the plain VMs

```bash
for v in 8 9 10; do
  sed "s|REPLACE_WITH_YOUR_SSH_PUBLIC_KEY|$KEY|" modification/vms/rhel$v-plain.yaml | oc apply -n $NS -f -
done
oc wait vm -n $NS rhel8-plain rhel9-plain rhel10-plain --for=condition=Ready --timeout=15m
```

They clone the default `rhel8`, `rhel9` and `rhel10` boot sources from
`openshift-virtualization-os-images`. Give cloud-init about a minute after
`Ready`, then confirm that none of them has a vsock device yet:

```bash
oc get vmi -n $NS rhel8-plain rhel9-plain rhel10-plain \
  -o custom-columns=NAME:.metadata.name,VSOCKCID:.status.VSOCKCID
```

`VSOCKCID` must be `<none>` for all three.

If a VM reports `Failure=True` with
`Error encountered while creating DataVolumes: DataVolume sourceRef not supported`
and stays `Stopped`, its DataSource was still being populated when the VM was
created and KubeVirt did not retry. Touching the VM makes it retry, and the
clone then runs normally:

```bash
oc annotate vm rhel8-plain -n $NS retry=$(date +%s) --overwrite
```

This only happens on a freshly installed cluster. Waiting until
`oc get datasource -n openshift-virtualization-os-images` shows `Ready=True`
for all three boot sources avoids it.

## 3. Reach them the usual way, over TCP

This is the starting point: the VM is reachable because it has an IP address.

```bash
for v in 8 9 10; do
  ./virtctl-1.10 ssh -i ~/.ssh/vsock_mod \
    -c 'cat /etc/redhat-release; echo $SSH_CONNECTION' cloud-user@vmi/rhel$v-plain/$NS
done
```

`SSH_CONNECTION` shows a real IP address here. After step 8 it shows
`UNKNOWN 65535 UNKNOWN 65535`, which is how you tell a vsock connection from a
TCP one.

## 4. Record the state before the change

```bash
modification/check-vsock-state.sh -n $NS -i ~/.ssh/vsock_mod -V ./virtctl-1.10 \
  rhel8-plain rhel9-plain rhel10-plain | tee /tmp/vsock-before.txt
```

The script only reads. It prints, per VM, the `autoattachVSOCK` setting on the
VM and on the VMI, the VMI's `VSOCKCID`, when the VMI and the `virt-launcher`
pod started, and — from inside the guest — the boot time, whether `/dev/vsock`
exists and how many vsock listeners there are. It reaches the guest over vsock
if it can and over TCP otherwise, and says which.

At this point every VM should show `dev_vsock=none` and `vsock_listeners=0`.

## 5. Enable the vsock device

```bash
for v in 8 9 10; do
  oc patch vm rhel$v-plain -n $NS --type merge \
    -p '{"spec":{"template":{"spec":{"domain":{"devices":{"autoattachVSOCK":true}}}}}}'
done
```

The patch itself never interrupts a running VM: it edits the VM template, not
the running VMI.

Patching the VMI instead does not work — KubeVirt only lets you modify running
VMI specs for hot-plugable devices (disks, network interfaces):

```bash
oc patch vmi rhel9-plain -n $NS --type merge \
  -p '{"spec":{"domain":{"devices":{"autoattachVSOCK":true}}}}'
# The request is invalid: : update of VMI object is restricted
```

So there is no way around the restart: the VM template plus `virtctl restart`
is the only path for an existing VM. See
[CNV-102413](https://redhat.atlassian.net/browse/CNV-102413) for the request to
remove this restriction.

## 6. Did the device appear, and was the VM restarted?

```bash
modification/check-vsock-state.sh -n $NS -i ~/.ssh/vsock_mod -V ./virtctl-1.10 \
  rhel8-plain rhel9-plain rhel10-plain | tee /tmp/vsock-after-patch.txt
diff /tmp/vsock-before.txt /tmp/vsock-after-patch.txt
```

Read the result like this:

| Field | Device attached live | Restart still needed |
|---|---|---|
| `VM   autoattachVSOCK` | `true` | `true` |
| `VM   RestartRequired` | `-` or `False` | `True` |
| `VMI  autoattachVSOCK` | `true` | `-` |
| `VMI  VSOCKCID` | a number | `-` |

`VMI created`, `pod started` and `guest booted` must be identical to
`/tmp/vsock-before.txt` in both columns — that is the proof the patch itself did
not restart anything.

**Measured on OpenShift Virtualization 5.1.0:** the right-hand column. The
patch sets `RestartRequired=True`, `VSOCKCID` stays empty, and nothing about the
running VMI changes. Expect the same on 4.20 and 5.0. The condition's message is
`a non-live-updatable field was changed in the template spec`; whether the field
should be live-updatable is
[CNV-102413](https://redhat.atlassian.net/browse/CNV-102413).

Do **not** use `/dev/vsock` in the guest as the evidence here. RHEL 10 loads the
`vsock` kernel modules and starts `sshd-vsock.socket` on the loopback transport
at boot, so `/dev/vsock` exists and `ss -l --vsock` shows a listener **even on a
VM with no vsock device at all** (confirmed on 5.1.0). `VSOCKCID` on the VMI is
the only trustworthy indicator; `virtctl ssh --vsock` is the only end-to-end
proof.

### 6a. Restart needed (the expected case)

```bash
for v in 8 9 10; do ./virtctl-1.10 restart rhel$v-plain -n $NS; done
oc wait vm -n $NS rhel8-plain rhel9-plain rhel10-plain --for=condition=Ready --timeout=10m
modification/check-vsock-state.sh -n $NS -i ~/.ssh/vsock_mod -V ./virtctl-1.10 \
  rhel8-plain rhel9-plain rhel10-plain | tee /tmp/vsock-after-restart.txt
```

`VSOCKCID` is now set, `RestartRequired` is gone and the VMI spec carries
`autoattachVSOCK: true`. `VMI created`, `pod started` and `guest booted` have all
moved — the VM did reboot. This is the only reboot in the whole flow; step 7
adds nothing to it.

On RHEL 8 and 9 `guest dev_vsock` becomes `/dev/vsock` and `vsock_listeners` is
still `0` until step 7. RHEL 10 is already reachable over vsock here, with no
guest change at all — `guest reached via` flips to `vsock` on its own.

### 6b. If the device did appear without a restart

Not observed on 5.1.0, but the script tells you if you see it: `VSOCKCID` set
and `guest booted` unchanged means the device was hot-plugged and the VM never
rebooted. Copy the output so the comparison in step 8 still works:

```bash
cp /tmp/vsock-after-patch.txt /tmp/vsock-after-restart.txt
```

That outcome would contradict the "takes effect after a restart" line in
[`../README.md`](../README.md) and the `rhel9-existing` check in
[`../test/verify-readme.sh`](../test/verify-readme.sh); both need updating, with
the OpenShift Virtualization and KubeVirt versions you saw it on.

## 7. Prepare the guests for vsock

The VM now has the device. Nothing in this step reboots the guest or interrupts
the VM — the whole change is made over a live SSH session.

### RHEL 8 and RHEL 9

Copy [`../guest/rhel8-rhel9/`](../guest/rhel8-rhel9/) into the guest and run
`install.sh`. It installs `sshd-vsock.socket` and `sshd-vsock@.service`, loads
the `sshd_vsock` SELinux module, and enables and starts the socket unit.

```bash
for v in 8 9; do
  ./virtctl-1.10 scp -r -i ~/.ssh/vsock_mod guest/rhel8-rhel9 cloud-user@vmi/rhel$v-plain/$NS:
  ./virtctl-1.10 ssh -i ~/.ssh/vsock_mod \
    -c 'sudo ./rhel8-rhel9/install.sh' cloud-user@vmi/rhel$v-plain/$NS
done
```

`install.sh` ends with `ss -l --vsock`, which must now list a listener on
port 22. Because `/dev/vsock` already exists, the `systemctl enable --now` in
the script both enables the socket for future boots and starts it immediately.

> Doing it the other way round — guest first, then `oc patch` — also works, and
> suits a customer whose guest team and cluster team are different people. The
> difference is that `systemctl enable --now` cannot start the socket on a VM
> with no `/dev/vsock`, so `install.sh` exits non-zero at that last step
> (`install_rc=1`, `systemctl is-active` reports `failed`). The unit is still
> enabled, and the restart in 6a brings it up with no further guest action.
> Verified on 5.1.0 with RHEL 9: after the restart `virtctl ssh --vsock` worked
> and `sshd-vsock.socket` was `active`.

### RHEL 10

Nothing to install. `systemd-ssh-generator` creates the vsock SSH listener on
its own, at boot, when `/dev/vsock` exists.

After a restart (6a) it has already run, so RHEL 10 is reachable with no guest
change at all.

Do not confirm this with `ls /dev/vsock` or `ss -l --vsock` — on RHEL 10 both
are already present before any vsock device exists, because the `vsock` modules
load and `sshd-vsock.socket` binds the loopback transport. Go straight to
step 8 and confirm with `virtctl ssh --vsock`, which is the real test:

```bash
./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod -c 'hostname' \
  cloud-user@vmi/rhel10-plain/$NS
```

If you saw the 6b case — device hot-plugged, no restart — the generator ran at
boot, before the device existed. Re-run it and start the unit it produces:

```bash
./virtctl-1.10 ssh -i ~/.ssh/vsock_mod \
  -c 'sudo systemctl daemon-reload; systemctl list-units --all "sshd*"; ss -l --vsock' \
  cloud-user@vmi/rhel10-plain/$NS
```

## 8. Reach the VMs over vsock

```bash
for v in 8 9 10; do
  ./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod \
    -c 'cat /etc/redhat-release; echo $SSH_CONNECTION; echo booted=$(uptime -s)' \
    cloud-user@vmi/rhel$v-plain/$NS
done
```

Two things to read off this:

- `SSH_CONNECTION=UNKNOWN 65535 UNKNOWN 65535` means the connection came in over
  vsock, not over inbound TCP. Over TCP you would see an IP address.
- `booted=` matches `guest booted` in `/tmp/vsock-after-restart.txt`, so the
  guest has not rebooted since the device was attached. Step 7 took effect on a
  running VM.

`scp` and `port-forward` work the same way:

```bash
./virtctl-1.10 scp --vsock -i ~/.ssh/vsock_mod ./file cloud-user@vmi/rhel9-plain/$NS:/tmp/
./virtctl-1.10 port-forward --vsock --vsock-tls=false vmi/rhel9-plain/$NS 2222:22
```

To prove vsock is carrying the session, disconnect the network in the guest and
try again — `virtctl ssh --vsock` keeps working, plain `virtctl ssh` does not:

```bash
./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod \
  -c 'sudo nmcli networking off' cloud-user@vmi/rhel9-plain/$NS
./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod -c 'ip -brief addr' cloud-user@vmi/rhel9-plain/$NS
./virtctl-1.10 ssh        -i ~/.ssh/vsock_mod -c 'true'            cloud-user@vmi/rhel9-plain/$NS   # fails
./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod \
  -c 'sudo nmcli networking on' cloud-user@vmi/rhel9-plain/$NS
```

## 9. Undo and clean up

On a real VM, to go back to where you started:

```bash
./virtctl-1.10 ssh --vsock -i ~/.ssh/vsock_mod -c 'sudo ./rhel8-rhel9/uninstall.sh' cloud-user@vmi/<vm>/$NS
oc patch vm <vm> -n $NS --type json \
  -p '[{"op":"remove","path":"/spec/template/spec/domain/devices/autoattachVSOCK"}]'
./virtctl-1.10 restart <vm> -n $NS
```

Removing `autoattachVSOCK` matters before the feature gate is turned off again:
a VM that still has it cannot be started while the gate is off.

For the throwaway VMs from this guide:

```bash
oc delete vm -n $NS rhel8-plain rhel9-plain rhel10-plain --ignore-not-found
rm -f ~/.ssh/vsock_mod ~/.ssh/vsock_mod.pub \
      /tmp/vsock-before.txt /tmp/vsock-after-patch.txt /tmp/vsock-after-restart.txt
```

## Verified

Every step above was run end to end on **OpenShift 5.0.1** with **OpenShift
Virtualization 5.1.0** — a nightly build from the `cnv-5.1-iib-catalog`
catalog, channel `nightly`, carrying KubeVirt v1.10.0-rc.1 — against freshly
cloned RHEL 8.10, RHEL 9.9 and RHEL 10.3 guests. The `virtctl` client was the
same v1.10.0-rc.1 build, so no version skew was involved here.

| Step | Result |
|---|---|
| 2. create plain VMs | ✅ `VSOCKCID` empty on all three |
| 3. `virtctl ssh` over TCP | ✅ `SSH_CONNECTION` shows the pod IP |
| 5. `oc patch` | ✅ `RestartRequired=True`, `VSOCKCID` still empty, VMI untouched |
| 6a. `virtctl restart` | ✅ `VSOCKCID` set on all three |
| 7. `install.sh` on RHEL 8, 9 | ✅ exit 0, listener on `*:22` |
| 7. RHEL 10, no guest change | ✅ reachable via vsock, `booted=` unchanged |
| 8. `virtctl ssh --vsock` | ✅ all three, `SSH_CONNECTION=UNKNOWN 65535 UNKNOWN 65535`, `booted=` unchanged after step 7 |
| 8. `scp --vsock` | ✅ 1 MiB file, checksums match |
| 8. `port-forward --vsock --vsock-tls=false` | ✅ ssh through the tunnel works |
| 8. guest networking off | ✅ `--vsock` works, plain `ssh` fails with `no route to host` |
| 9. undo | ✅ `VSOCKCID` empty again, vsock refused, TCP fine |

Two deviations from [`../README.md`](../README.md) on 5.1.0:

- The `VSOCK` feature gate was **already on** and the
  `kubevirt.kubevirt.io/jsonpatch` annotation was empty, so no gate change was
  needed at all. The README's "off by default, needs the unsupported annotation"
  no longer holds for 5.1.
- Creating the VMs while the `rhel8`/`rhel10` DataSources were still populating
  left those two VMs permanently `Stopped` with `DataVolume sourceRef not
  supported`; KubeVirt did not retry until the VM was touched. See step 2.
