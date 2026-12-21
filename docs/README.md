# macHA Documentation

This directory contains technical documentation for **macHA** (*macOS Home Assistant*), covering its architecture, platform caveats, security and recovery model, development workflow, and feature design documents.

## Contents

- **[Architecture](architecture.md)** — High-level system design, module layout, VM runtime (`containerization` / `Virtualization.framework`), Supervisor V1/V2 API, per-app gateways, networking, Ingress, storage, USB-serial bridging, PulseAudio host audio bridge, Bluetooth proxy, self-updating, and backup/restore pipelines.
- **[Caveats & Limitations](caveats.md)** — macOS and Apple `containerization` constraints, hardware/serial/network/storage limitations, Supervisor app capability compatibility matrix, and unsupported HAOS/Docker APIs.
- **[Data Layout, Security & Recovery](data-security-and-recovery.md)** — On-disk directory structure, trust boundaries, macOS entitlements and privacy permissions, logging, and crash-safety mechanisms (`SupervisorGuestFence` and `SupervisorRestoreJournal`).
- **[Development & Testing](development.md)** — Prerequisites, building and code signing the `.app` bundle, running unit and VM integration tests, architectural conventions, and `defaults` configuration.
- **[Bluetooth Proxy Design](bluetooth-proxy.md)** — Architecture and protocol design for exposing the Mac's built-in Bluetooth radio to Home Assistant Core via the ESPHome Native API.
