# KVM for pods

KVM is the Linux kernel feature that lets a virtual machine run on the real CPU. A pod reaches it through the
device file `/dev/kvm`. Without it, QEMU emulates every instruction and a guest such as Windows is too slow to use.
Setup and checks are in [runbooks/17_kvm.md](runbooks/17_kvm.md).

- A pod asks for the device and nothing else:

  ```yaml
  resources:
    limits:
      devic.es/kvm: "1"
  ```

- **A device plugin, not a privileged pod.** A privileged pod is root on its node, with every device and no
  seccomp profile. The plugin gives the pod one device file and no extra right.
- **A host path alone does not work.** The container runtime lets a container open only the device files on its
  list, and a host path adds none to it.
- **`generic-device-plugin`, not KubeVirt.** KubeVirt brings two operators for a need of one device file.
  The chart is `argo_apps/platform/charts/02_kvm_device_plugin`, wave 2.
- **`count: 4` caps the pods per node** that hold the device at once. It is a cap on mistakes, not a limit of
  KVM. A fifth pod stays Pending.
- **The plugin namespace is `privileged`**, because the plugin mounts `/dev` of the node. The plugin pod itself
  drops all capabilities, has a read-only root file system and uses the default seccomp profile. The pod that
  uses the device needs no such level.
- The plugin runs on amd64 nodes only. No workload here runs a VM on an arm64 node.
