# Image factory schematic per node. Default (control-plane VMs on Proxmox): amd64 + qemu-guest-agent.
# Class rk1 (TuringPi RK1 workers): turingrk1 overlay + storage/hardware extensions.
# Check the IDs with `just talos-schematic-ids` (expected: ce4c9805… for the VMs, 33d0b178… for the RK1s).
{{- if has "rk1" .Node.Classes }}
overlay:
  image: siderolabs/sbc-rockchip
  name: turingrk1
customization:
  systemExtensions:
    officialExtensions:
      - siderolabs/drbd
      - siderolabs/fuse3
      - siderolabs/gvisor
      - siderolabs/iscsi-tools
      - siderolabs/nfs-utils
      - siderolabs/nvme-cli
      - siderolabs/rockchip-rknn
      - siderolabs/util-linux-tools
{{- else }}
customization:
  systemExtensions:
    officialExtensions:
      - siderolabs/qemu-guest-agent
{{- end }}
