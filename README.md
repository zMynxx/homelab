# Homelab Infrastructure

Declarative, reproducible homelab infrastructure - network, compute, and GitOps-managed services.

## Repository Structure

```
homelab/
├── network/          # Network infrastructure (OPNsense firewall/router, VLANs, AdGuard, Defguard)
├── infra/            # Talos cluster config (topf), Ansible (Proxmox/LXC/OPNsense), TinyCA, architecture docs
├── gitops/           # ArgoCD-managed Kubernetes applications (source of truth for cluster manifests)
├── docs/             # Design plans
├── just/             # just recipes
└── memory/           # Agent memory
```

### 📡 Network (`network/`)
- OPNsense firewall/router configuration
- Multi-VLAN segmentation
- HAProxy reverse proxy
- DNS, DHCP, firewall rules

### 🏗️ Infrastructure (`infra/`)
- **Kubernetes**: Talos Linux cluster on TuringPi2 (3x RK1 ARM64)
- **PKI**: Step-CA certificate authority (tinyca on Raspberry Pi)
- **Documentation**: Architecture and design decisions

### 🚀 GitOps (`gitops/`)
- ArgoCD-managed applications
- SOPS-encrypted secrets
- Declarative cluster state

## Quick Start

See individual directory READMEs for detailed setup instructions:
- [Network Setup](network/README.md)
- [Infrastructure Setup](infra/README.md)
- [GitOps Workflow](gitops/README.md)

## Architecture

Refer to `infra/docs/ARCHITECTURE.md` for the complete design document.

## License

See [LICENSE](LICENSE)