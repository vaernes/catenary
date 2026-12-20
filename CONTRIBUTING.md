# Contributing to Catenary OS

Thank you for your interest in contributing to Catenary OS. This is a passion project and hobby OS embracing flexible, unconstrained AI coding agents in a bare-metal environment. These guidelines keep contributions consistent with the project's architecture and bring-up discipline while empowering AI-assisted workflows.

## Architecture Constraints

Catenary OS is a freestanding x86_64 microkernel and Type-1 hypervisor. All contributions must respect the boundaries defined in [CONSTITUTION.md](CONSTITUTION.md):

- **Ring 0** is limited to physical memory allocation, CPU scheduling, Intel VT-x management, and local IPC. Device drivers, network stacks, and POSIX abstractions belong in user space.
- **Target scope and planning**: Direct Linux MicroVMs and full Linux/Windows VMs, standalone and cross-node guest networks, a shared cluster UI, and virtual storage are described in [PROJECT.md](PROJECT.md). Keep all project plans and future acceptance criteria there rather than creating separate planning files, and distinguish them from implemented behavior.
- **Independent platform code**: Independently author future Catenary components; do not copy, adapt, port, wrap, or substitute known platform implementations. Published specifications and established algorithms may be used. Existing tools, guest operating systems, explicitly approved licensed guest firmware/drivers, and optional guest Linux/KVM are exceptions; record their approval and provenance. Do not invent cryptographic primitives; other new third-party runtime code requires explicit approval.
- **Failure safety**: Keep network and storage policy in Ring 3, fail closed on missing authority or stale policy, and preserve the planned metadata-quorum, two-durable-copy, fencing, and recovery contracts. IPv6-first host control does not preclude IPv4 guest traffic.
- **AI-Assisted Development**: AI agents and human contributors are encouraged to rapidly prototype, implement features end-to-end, and refactor across kernel and user-space boundaries.
- **Interface-First**: define or refine Zig types, constants, and memory layout invariants alongside implementation plumbing.
- **Iterative Progress**: move in clear, verifiable steps, validating changes with build and smoke test scripts.
- **Evidence-Driven Debugging**: diagnose triple faults and VMX failures using serial output, logs, and register dumps.

## Development Environment

See [docs/SETUP.md](docs/SETUP.md) for prerequisites and build instructions.

Quick start:

```sh
zig build          # build the kernel
./run_qemu.sh      # run with serial output to stdout
./test_qemu.sh     # headless smoke test

# direct VMX/Linux validation
SMOKE_PROFILE=vmx-linux ./test_qemu.sh

# integrated services-owned VMX/Linux validation
SMOKE_PROFILE=vmx-linux-services ./test_qemu.sh
```

## Reporting Bugs

Open a GitHub issue and include:

- A description of the incorrect behaviour
- The last few lines of serial output before the failure
- The QEMU exit code or register dump if a triple fault occurred
- The exact `zig build` flags used

## Pull Requests

- Keep changes small and focused. One pull request, one concern.
- Run `zig build` before submitting.
- For boot-path or VMX changes, include serial output confirming the expected milestone is still reached.
- For guest-handoff or service-owned MicroVM changes, prefer the matching `SMOKE_PROFILE` run and mention which profile you validated.
- Label model results, live QEMU integration, and physical hardware/guest tests separately. Do not describe synthetic storage, a no-op flush, simulated traces, or unrun tests as evidence of durability or system acceptance. See the acceptance criteria in [PROJECT.md](PROJECT.md) and the historical test record in [TEST_INFRA.md](TEST_INFRA.md).
- Update the relevant markdown when build flags, smoke profiles, guest-rootfs workflow, or generated artifacts change.
- Document any hardware behaviour, calling convention, or boot-time assumption that is not obvious from the code.
- Do not add features, abstractions, or refactors beyond the stated scope of the change.

## Code Style

- Follow the naming and formatting conventions of the surrounding code.
- Keep the unsafe surface (`packed`, `extern`, inline assembly, bitfields) as small as possible.
- Memory ownership must be explicit. Document allocator or frame ownership where it is not obvious from context.

## Security Vulnerabilities

This repo does not currently publish a separate `SECURITY.md` process document.
If the issue is not sensitive, open a normal GitHub issue with reproduction details.
If private coordination is needed, use GitHub's private reporting flow if it is enabled for the repository.
