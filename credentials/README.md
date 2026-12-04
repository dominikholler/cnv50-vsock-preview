# Rotate SSH keys on running VMs with virtctl credentials

These examples create RHEL 8, 9 and 10, Ubuntu and Windows Server 2025 VMs with
a placeholder SSH key that cannot be used to log in. You then add a valid key to
each running VM with `virtctl credentials`, remove the placeholder key, and
verify that login works over VSOCK.

## Before you start

Complete steps 1 to 3 of [`../README.md`](../README.md):

- enable the `VSOCK` feature gate
- install a `virtctl` client that supports `--vsock`
- grant non-cluster-admin users the vsock access Role

Set the namespace for the example VMs:

```bash
NS=<namespace>
```

## Files

```
credentials/vms/rhel8.yaml       RHEL 8 VM and SSH key Secret
credentials/vms/rhel9.yaml       RHEL 9 VM and SSH key Secret
credentials/vms/rhel10.yaml      RHEL 10 VM and SSH key Secret
credentials/vms/ubuntu.yaml      Ubuntu VM and SSH key Secret
../guest/qemu-ga-ssh.cil         RHEL 8 guest agent policy
```

## 1. Create the valid key

```bash
ssh-keygen -t ed25519 -f ~/.ssh/valid -N '' -C valid
```

The examples already contain the unusable placeholder key
`REPLACE_WITH_AN_INVALID_SSH_PUBLIC_KEY`.

## 2. Create the Linux VMs

Each manifest creates the SSH key Secret first and then the VM that references
it.

```bash
for v in rhel8 rhel9 rhel10 ubuntu; do
  oc apply -n $NS -f credentials/vms/$v.yaml
done

oc wait vm -n $NS rhel8-credentials rhel9-credentials rhel10-credentials \
  ubuntu-credentials --for=condition=Ready --timeout=20m
```

Wait until the guest agent and access credentials are ready:

```bash
for v in rhel8 rhel9 rhel10 ubuntu; do
  oc get vmi -n $NS $v-credentials -o jsonpath='{.metadata.name} {.status.conditions[?(@.type=="AgentConnected")].status} {.status.conditions[?(@.type=="AccessCredentialsSynchronized")].status}{"\n"}'
done
```

Both conditions must be `True`.

## 3. Confirm that no key works yet

```bash
for pair in rhel8:cloud-user rhel9:cloud-user rhel10:cloud-user ubuntu:ubuntu; do
  v=${pair%%:*}; u=${pair#*:}
  ./virtctl-1.10 ssh --vsock -i ~/.ssh/valid \
    -c 'echo should-fail' $u@vmi/$v-credentials/$NS
done
```

Each command must fail with `Permission denied (publickey)`.

## 4. Add the valid key to the running VMs

```bash
for pair in rhel8:cloud-user rhel9:cloud-user rhel10:cloud-user ubuntu:ubuntu; do
  v=${pair%%:*}; u=${pair#*:}
  ./virtctl-1.10 credentials add-ssh-key --force \
    --user $u --file ~/.ssh/valid.pub $v-credentials -n $NS
done
```

`--force` is needed because the example Secrets are created from manifests. A
Secret created by `virtctl credentials add-ssh-key --create-secret` does not
need `--force` for later updates.

The change usually appears within one to two minutes. Verify it:

```bash
./virtctl-1.10 ssh --vsock -i ~/.ssh/valid \
  -c 'echo valid-ok' cloud-user@vmi/rhel8-credentials/$NS
```

## 5. Remove the placeholder key

```bash
for pair in rhel8:cloud-user rhel9:cloud-user rhel10:cloud-user ubuntu:ubuntu; do
  v=${pair%%:*}; u=${pair#*:}
  ./virtctl-1.10 credentials remove-ssh-key --force \
    --user $u --value REPLACE_WITH_AN_INVALID_SSH_PUBLIC_KEY \
    $v-credentials -n $NS
done
```

After the change has been applied, the placeholder key is rejected and the valid
key still works.

## 6. Windows Server 2025

Windows uses [`../vms/windows2k25-vsock.yaml`](../vms/windows2k25-vsock.yaml)
with one change: the VM is created halted so the SSH key Secret can be attached
before the first boot.

```bash
sed 's/runStrategy: Always/runStrategy: Halted/' vms/windows2k25-vsock.yaml |
  oc apply -n $NS -f -

./virtctl-1.10 credentials add-ssh-key --create-secret \
  --user Administrator --value REPLACE_WITH_AN_INVALID_SSH_PUBLIC_KEY \
  windows2k25-vsock -n $NS

./virtctl-1.10 start windows2k25-vsock -n $NS
```

The ISO must be imported once with
[`../vms/windows2k25-iso.yaml`](../vms/windows2k25-iso.yaml). Press a key at the
`Press any key to boot from CD or DVD` prompt in the VNC console, as described
in [`../README.md`](../README.md). The rest of the installation is unattended
and takes 30 to 45 minutes.

Wait until `AgentConnected` and `AccessCredentialsSynchronized` are `True`, then
rotate the key:

```bash
./virtctl-1.10 credentials add-ssh-key \
  --user Administrator --file ~/.ssh/valid.pub windows2k25-vsock -n $NS

./virtctl-1.10 credentials remove-ssh-key \
  --user Administrator --value REPLACE_WITH_AN_INVALID_SSH_PUBLIC_KEY \
  windows2k25-vsock -n $NS
```

Log in over VSOCK:

```bash
./virtctl-1.10 ssh --vsock -i ~/.ssh/valid \
  -c 'hostname' Administrator@vmi/windows2k25-vsock/$NS
```

## Other virtctl credentials commands

| Command | What it does |
|---|---|
| `add-ssh-key --user U --file K VM` | Updates the Secret already assigned to user U. If there is none, it creates one. |
| `add-ssh-key --create-secret --user U --file K VM` | Creates a new Secret and adds an access credential to the VM template. On a stopped VM the key applies at the next start. On a running VM it needs `--force` and takes effect after a restart. |
| `add-ssh-key --update-secret --user U --secret S --file K VM` | Adds the key to the named Secret. |
| `add-ssh-key --force ...` | Allows the command to change a Secret that is not owned by the VM. |
| `remove-ssh-key --user U --value K VM` | Removes one key from the user's Secret. |
| `credentials set-password --user U --password P VM` | Sets a user password. |

Only Secrets that the running VMI already references are updated without a
restart. That is why the examples create the access credential and the initial
key before the VM starts.

## Clean up

```bash
oc delete vm -n $NS rhel8-credentials rhel9-credentials rhel10-credentials \
  ubuntu-credentials windows2k25-vsock --ignore-not-found

oc delete secret -n $NS rhel8-credentials-ssh rhel9-credentials-ssh \
  rhel10-credentials-ssh ubuntu-credentials-ssh --ignore-not-found

oc delete cm -n $NS windows2k25-vsock-sysprep --ignore-not-found

rm -f ~/.ssh/valid ~/.ssh/valid.pub
```

## Verified

Everything below was run on OpenShift 4.20.48 with OpenShift Virtualization
4.20.42 on 2026-12-04, using `virtctl` v1.10.0-beta.0.

| Guest | Create with placeholder key | Valid key rejected first | Add key with virtctl credentials | VSOCK login | Placeholder key removed |
|---|---|---|---|---|---|
| RHEL 8.10 | ✅ | ✅ | ✅ | ✅ | ✅ |
| RHEL 9.9 | ✅ | ✅ | ✅ | ✅ | ✅ |
| RHEL 10.3 | ✅ | ✅ | ✅ | ✅ | ✅ |
| Ubuntu 26.04.1 | ✅ | ✅ | ✅ | ✅ | ✅ |
| Windows Server 2025 | ✅ | ✅ | ✅ | ✅ | ✅ |
