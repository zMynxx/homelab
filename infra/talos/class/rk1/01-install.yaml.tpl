# RK1 modules boot from eMMC/SD (/dev/mmcblk*); the NVMe is reserved for Piraeus/DRBD
# (10-nvme-storage.yaml). Replaces the legacy `installDiskSelector: {size: ">= 8GB", type: sd}`:
# the CEL disk selector has no `type` field, the device path is the equivalent.
#
# The installer image keeps the legacy `factory.talos.dev/installer/<id>` path the nodes run today.
# For overlay schematics it is NOT the same image as topf's default `metal-installer/<id>` (the
# manifest digests differ, for the VM schematic they are identical), and the overlay decides the
# RK1 boot chain, so do not switch without testing on one node. `topf upgrade` still reads the
# schematic ID and Talos version from this reference.
apiVersion: v1alpha1
kind: UnattendedInstallConfig
installer:
  image: factory.talos.dev/installer/{{ .Node.ResolvedSchematicID }}:v{{ .TalosVersion }}
provisioning:
  diskSelector:
    match: disk.dev_path.startsWith("/dev/mmcblk") && disk.size >= 8u * GB
  wipe: false
