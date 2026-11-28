# Runbook: KVM

Why KVM is set up this way: [../17_kvm.md](../17_kvm.md).

## Verify

Check that the node advertises the device and the plugin runs:

```bash
kubectl get node <amd64 node> -o jsonpath='{.status.allocatable}' | jq   # expect devic.es/kvm: "4"
kubectl -n kvm-device-plugin get pods -o wide                            # one pod per amd64 node
```

## Prove

Prove that a pod gets a working device, not only a slot. The pod requests the resource and nothing else.
The command prints `12`, the version of the KVM interface:

```bash
kubectl run kvm-check --rm -i --restart=Never --image=python:3-alpine \
  --overrides='{"spec":{"containers":[{"name":"kvm-check","image":"python:3-alpine",
    "command":["python3","-c","import fcntl,os;print(fcntl.ioctl(os.open(\"/dev/kvm\",os.O_RDWR),0xAE00,0))"],
    "resources":{"limits":{"devic.es/kvm":"1"}}}]}}'
```
