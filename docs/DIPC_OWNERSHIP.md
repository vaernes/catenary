# DIPC Page Ownership and Lifetime

This document defines ownership transfer for DIPC page-backed messages.
The current page and routing interfaces are in [DIPC](../src/ipc/dipc.zig)
and [the router](../src/ipc/router.zig). The proposed guest data-plane grant
contract is in [PROJECT.md](../PROJECT.md#plan-grants) and is not implemented.

## Invariants

- A DIPC message is one physical page allocated by Ring 0 PMM.
- At any time, exactly one subsystem owns disposal rights for a page.
- The current owner is responsible for calling `dipc.freePageMessage(page_phys)` when routing/processing ends.

## Ownership States

1. Sender-owned
- Created by `dipc.allocPageMessage(...)`.
- Owner: caller that requested allocation.
- May be released immediately on local failure.

2. Router-owned
- Entered when `router.routePage(...)` accepts the page.
- Owner: router path until it successfully hands off to a destination queue.
- On routing error, ownership remains with caller (no implicit free).

3. Local thread queue-owned
- Entered when route result is `DeliveredLocal`.
- Owner: destination thread mailbox consumer.
- Consumer frees page after decode/processing.

4. Net daemon queue-owned
- Entered when route result is `HandedToNetd`.
- Owner: net daemon thread/service that dequeues page.
- Net daemon frees page after local delivery or remote-forward completion.

5. MicroVM bridge queue-owned
- Entered when route result is `QueuedForMicrovm`.
- Owner: [MicroVM bridge](../src/vmm/microvm_bridge.zig) queue consumer.
- Owner transfers to MicroVM transport/dispatch path; final consumer frees page.

## Control Plane Messages

- `control_handler.handleKernelControlPage(...)` reads and validates the page.
- Callers currently free control pages after handler return.
- Handler does not claim long-term ownership.

## Security/Validation Requirements

Before any ownership handoff, the receiver must verify:

- DIPC wire magic/version/header length.
- Payload bounds (`payload_len <= MAX_PAYLOAD`).
- Message authentication tag (`dipc.verifyPageAuth(...)`).

Any failed validation keeps ownership with current holder, which must free or quarantine the page.

## Netd Ownership and Extensibility (Phase 10)

- **Boundary**: The intended architecture places external packet interfaces, off-node routing policy, address assignment, and higher-level networking in Ring 3. The current [netd](../src/user/netd.zig), [virtual-switch policy core](../src/user/protocols/virtual_switch.zig), and [router](../src/ipc/router.zig) are partial implementations, not a complete virtual network or policy system. Guest TX no longer falls back to raw NIC transmission; with no configured vNIC binding or policy, it is dropped. Kernel ingress is accepted only from netd for a running MicroVM, but the current DIPC-page path is not yet a scoped guest-memory grant.
- **Capability tokens**: The [service bootstrap](../src/services/service_bootstrap.zig) supplies a startup token and syscall restrictions. Their existence alone does not prove complete isolation or the proposed capability-limited packet grants in [PROJECT.md](../PROJECT.md#plan-grants).
- **Remote authentication**: The current cluster-wide DIPC HMAC is distinct from the node-local page tag and has a known replay gap; it is not encryption or per-node identity. See [cluster orchestration](../PROJECT.md#plan-cluster--current-implementation-and-limits).
