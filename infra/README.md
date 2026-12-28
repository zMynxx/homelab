# Infrastructure Layer

This directory contains physical infrastructure setup and cluster configuration.

## Contents

### Kubernetes Cluster
- **talos/** - Talos Linux cluster configuration
  - TuringPi2 with RK1 ARM64 nodes
  - Declarative machine configs managed with topf

### PKI / Certificate Authority
- **tinyca/** - Step-CA (smallstep) certificate authority setup
  - Raspberry Pi deployment
  - YubiKey-backed root certificate
  - External root of trust for the cluster

### Ansible
- **ansible/** - Proxmox, OPNsense and LXC app automation (playbooks, roles, vars)

### Documentation
- **docs/** - Architecture documentation and design decisions
  - ARCHITECTURE.md - Complete homelab design document

## Infrastructure Components

- **TuringPi2** - Kubernetes cluster (3x Turing RK1 ARM64 nodes)
- **Raspberry Pi** - Step-CA certificate authority (tinyca)
- **TrueNAS** - Network storage (future)

## Current Focus

Active development is on the Talos Kubernetes cluster, Step-CA PKI infrastructure and Ansible-managed Proxmox/LXC services. Kubernetes manifests live in `gitops/`.
