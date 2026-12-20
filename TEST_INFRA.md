# Catenary OS Phase 9 — Historical Reference-Model Test Infrastructure

## 1. Overview & Dual Track Test Philosophy
This document preserves historical test descriptions for **Phase 9: Multi-VCPU, SMP MicroVMs & Live Serial Console**. The suite was called E2E, but its Tier 1–4 Python cases exercised reference models and simulated inputs, not an opaque-box or end-to-end execution of Catenary OS. The historical 50/50 report and the Python suite are not present in this checkout, so that result cannot be independently checked here; it is not evidence of live guests or hardware isolation.

The historical `tests/test_harness.py` supplied independent Python EPT, scheduler, UART, UI, and milestone-matcher models; its EPT model used a mapping dictionary, not the kernel's page-table walker. The Tier 4 scenarios used literal simulated boot traces and guest responses. They did not launch QEMU or exercise actual guests, and their assertions could be weaker than the objectives below.

**Current smoke-profile scope:** [test_qemu.sh](test_qemu.sh) contains a `phase9` profile with separately attributed guest markers and monitor-key injection. [PROJECT.md](PROJECT.md) records historical QEMU results; the profile's presence alone is not a new successful run.

In accordance with the Dual Track development lifecycle:
- **Requirement context**: The historical descriptions cite `ORIGINAL_REQUEST.md` and [PROJECT.md](PROJECT.md); their R1–R4 labels are retained as intended contracts, not proof of implementation or completeness. The Python cases inspect their own models and constants, so they are not opaque-box tests of the system.
- **Progressive model checks**: Local fixtures express selected arithmetic, state-machine, and log-pattern expectations. They do not independently verify the implementation that inspired them.
- **Expected-output sources**: Intel SDM Vol 3C, the 16550 UART specification, and the project interface descriptions inform the intended expectations; the simplified models are not themselves authoritative hardware or ABI conformance evidence.
- **Adversarial targets**: The historical descriptions include memory boundaries, buffer wrapping, FIFO overflow, character escaping, invalid VMIDs, and affinity violations. Some are modeled; other entries below are objectives, not demonstrated system behavior.

---

## 2. Feature Inventory & Mapping

The historical Phase 9 plan names four primary functional pillars. The interfaces and milestones in this table are **expected contracts**, not verified implementation results:

| Feature ID | Pillar / Requirement | Scope & Interface Contracts | Target Milestones |
|------------|----------------------|-----------------------------|-------------------|
| **F1** | **R1. Independent EPT Roots & VMCS per Instance** | PML4 radix-tree translation `translateEptGpaToHpa(root, gpa)`, dedicated VMCS physical pages, independent GPA->HPA mappings, zero-page/cmdline isolation | M1 (`src/arch/x86_64/vmx.zig`, `microvm_registry.zig`) |
| **F2** | **R2. Concurrent Multi-MicroVM Execution Across SMP Cores** | Per-core VMX initialization (`per_cpu_vmxon`), per-core host exit stack, per-core `VMCS_HOST_TR_BASE` via `gdt.tssBaseForCpu(cpu)`, `Thread.pinned_cpu` core affinity, scheduler AP dispatch | M1 (`smp.zig`, `gdt.zig`, `scheduler.zig`, `microvm_bridge.zig`) |
| **F3** | **R3. Live Guest Serial Console Switching in windowd** | Syscalls `SYS_GET_VM_CONSOLE_LOG = 28` and `SYS_VM_CONSOLE_INJECT = 29`, virtual 16550 UART (4KB circular TX, 256B RX FIFO, LSR/IIR/IER IRQ4), `Pane.guest_console = 3`, `DMA_CONSOLE_SLOT = 3`, hotkeys `[F6]`, `[F7]`, `[F8]`, `[C]`/`[Enter]` | M2 & M3 (`syscall_abi.zig`, `lib.zig`, `service_bootstrap.zig`, `windowd.zig`) |
| **F4** | **R4. Automated Phase 9 Smoke Test Profile** | `SMOKE_PROFILE=phase9`, SMP>=2 enforcement, `inject_ui_phase9_keys` via QEMU monitor socket, milestone pattern validation, clean exit 0; the historical model cases do not validate this script | M4, historically reported in [PROJECT.md](PROJECT.md) |

---

## 3. 4-Tier Test Design Methodology

The historical runner inventory comprised 50 Python cases in four tiers. The following tree is a historical inventory, **not files available in this checkout**. The cases were model/reference checks, including simulated scenarios:

```
tests/
├── __init__.py
├── test_harness.py                     # Shared models, reference oracles, and test fixtures
├── run_e2e_tests.py                    # Legacy-named CLI runner with tier filtering & colored report
├── run_e2e_tests.sh                    # Shell wrapper script
├── tier1_feature_coverage/             # Tier 1: Modeled feature behavior (20 cases: 5 per feature)
│   ├── __init__.py
│   ├── test_r1_ept_vmcs.py             # T1.F1: 5 tests
│   ├── test_r2_smp_concurrency.py      # T1.F2: 5 tests
│   ├── test_r3_console_windowd.py      # T1.F3: 5 tests
│   └── test_r4_smoke_profile.py        # T1.F4: 5 tests
├── tier2_boundaries/                   # Tier 2: Modeled boundaries and edge conditions (20 cases)
│   ├── __init__.py
│   ├── test_r1_ept_boundaries.py       # T2.F1: 5 tests
│   ├── test_r2_smp_boundaries.py       # T2.F2: 5 tests
│   ├── test_r3_console_boundaries.py   # T2.F3: 5 tests
│   └── test_r4_smoke_boundaries.py     # T2.F4: 5 tests
├── tier3_combinations/                 # Tier 3: Modeled pairwise interactions (6 cases)
│   ├── __init__.py
│   └── test_pairwise_combinations.py   # T3: R1+R2, R1+R3, R1+R4, R2+R3, R2+R4, R3+R4
└── tier4_scenarios/                    # Tier 4: Simulated operational scenarios (4 cases)
    ├── __init__.py
   └── test_real_world_scenarios.py    # T4: simulated boot, operator session, buffer wrap, recovery
```

---

## 4. Historical Model-Check Matrix

All descriptions below state an expected contract or a check against simulated values; they do not establish that the real system implements it. The original IDs and case labels are retained. The labels are historical shorthand, not necessarily the literal Python method names.

### Tier 1: Modeled Feature Coverage (>=5 per feature = 20 cases)

| Test ID | Feature | Historical Case Name | Expected Contract / Model Check |
|---------|---------|----------------|--------------------------------|
| `T1_F1_01` | F1 | `test_ept_pml4_radix_structure` | Expected 4-level 48-bit GPA translation through PML4 -> PDPT -> PD -> PT and offset arithmetic; the model checks index arithmetic and a dictionary mapping, not a real radix-tree walk. |
| `T1_F1_02` | F1 | `test_ept_independent_address_spaces` | Model distinct roots mapping identical GPA `0x100000` to different HPA frames; actual MicroVM isolation remains to be verified. |
| `T1_F1_03` | F1 | `test_vmcs_dedicated_physical_pages` | Compare simulated distinct, 4KB-aligned VMCS page addresses; no physical allocation is exercised. |
| `T1_F1_04` | F1 | `test_ept_identity_mapping_isolation` | Model separate zero-page (`0x7000`) and cmdline (`0x20000`) mappings for two instances. |
| `T1_F1_05` | F1 | `test_vmcs_revision_id_header` | Check a simulated 31-bit VMCS revision header and shadow bit; no `IA32_VMX_BASIC` MSR is read. |
| `T1_F2_01` | F2 | `test_per_core_vmxon_state` | Model per-core VMXON flags and distinct addresses; actual CR4.VMXE, VMXON, and AP bring-up are not exercised. |
| `T1_F2_02` | F2 | `test_per_core_host_exit_stack` | Model distinct, aligned host stacks; preventing cross-core RSP corruption is an expected hardware contract. |
| `T1_F2_03` | F2 | `test_per_core_tss_base_in_vmcs` | Compare modeled per-core TSS addresses; loading `VMCS_HOST_TR_BASE` from `gdt.tssBaseForCpu(cpu_id)` is not exercised. |
| `T1_F2_04` | F2 | `test_thread_core_affinity_binding` | Check modeled `Thread.pinned_cpu` eligibility on each core, not actual scheduler dispatch. |
| `T1_F2_05` | F2 | `test_concurrent_vm_exit_handling` | Sequentially select two pinned model threads; real concurrent execution and VM-exit handling are expected but not tested here. |
| `T1_F3_01` | F3 | `test_guest_console_pane_definition` | Compare modeled `Pane.guest_console = 3` and `DMA_CONSOLE_SLOT = 3`, not the live `windowd` definition. |
| `T1_F3_02` | F3 | `test_syscall_abi_console_definitions` | Compare locally declared values `SYS_GET_VM_CONSOLE_LOG = 28` and `SYS_VM_CONSOLE_INJECT = 29`; the test does not read the ABI. |
| `T1_F3_03` | F3 | `test_windowd_syscall_whitelist` | Check bits 28 and 29 in a locally constructed mask; the service bootstrap allow-list is not inspected. |
| `T1_F3_04` | F3 | `test_virtual_uart_dual_path_tx` | Model port `0x3F8` output in a 4KB ring and a `[vm<id>]` mirror string; no physical COM1 is exercised. |
| `T1_F3_05` | F3 | `test_windowd_console_switching_hotkeys` | Model `[F6]`, `[F7]`, and `[F8]` switching; `[C]`/`[Enter]` and the live viewport are historical expected contracts, not checked by this case. |
| `T1_F4_01` | F4 | `test_smoke_profile_phase9_argument_handling` | Check `-Dvmm_active=true -Dvmm_launch_linux=true` in a simulated argument string, not the script's profile handling. |
| `T1_F4_02` | F4 | `test_smp_requirement_validation` | Check a local `SMP >= 2` predicate; no QEMU invocation is made. |
| `T1_F4_03` | F4 | `test_qemu_monitor_phase9_key_injection` | Construct mock `sendkey` strings for form submission and console switching; no monitor socket is contacted. |
| `T1_F4_04` | F4 | `test_milestone_pattern_assertion` | Match EPT, AP vmlaunch, guest-init, and console-switch markers against a literal simulated log. |
| `T1_F4_05` | F4 | `test_clean_termination_and_exit_code` | Map a simulated milestone boolean to exit code 0; actual QEMU termination and cleanup are not checked. |

### Tier 2: Modeled Boundary & Corner Cases (>=5 per feature = 20 cases)

| Test ID | Feature | Historical Case Name | Expected Contract / Model Check |
|---------|---------|----------------|--------------------------------|
| `T2_F1_01` | F1 | `test_ept_gpa_zero_page_boundary` | Model translation of GPA `0x0000_0000` without treating it as NULL. |
| `T2_F1_02` | F1 | `test_ept_high_memory_boundary` | Model GPA `0x1FFF_FFFF`, the example 512 MiB boundary; this does not establish a real guest memory limit. |
| `T2_F1_03` | F1 | `test_ept_unmapped_gpa_fault` | Model an unmapped 1 GiB GPA returning `None`; an actual EPT-violation exit is not triggered. |
| `T2_F1_04` | F1 | `test_vmcs_page_alignment_enforcement` | Check a local 4096-byte alignment predicate; no VMCS allocation or hardware enforcement is exercised. |
| `T2_F1_05` | F1 | `test_ept_multi_instance_page_table_isolation` | Remap one model root and check that another model root is unchanged. |
| `T2_F2_01` | F2 | `test_smp_core_affinity_mismatch_rejection` | Model rejection of a thread pinned to a different core. |
| `T2_F2_02` | F2 | `test_unpinned_thread_fallback` | Model eligibility of unpinned non-VMX threads on either core. |
| `T2_F2_03` | F2 | `test_microvm_registry_concurrent_spinlock` | Serialize 50 simulated registrations with a Python lock; the actual registry spinlock and its race-freedom are not exercised. |
| `T2_F2_04` | F2 | `test_max_smp_cores_boundary` | Initialize an eight-core model and check an out-of-range lookup, not the live per-CPU arrays. |
| `T2_F2_05` | F2 | `test_vmexit_reentry_preserves_core_context` | A toy handler increments a simulated register; preserving real guest and host context across VM-exits remains an expected contract. |
| `T2_F3_01` | F3 | `test_circular_tx_buffer_overflow_wrap` | Write 5000 bytes to the model's 4096-byte UART ring and compare the retained tail. |
| `T2_F3_02` | F3 | `test_rx_fifo_capacity_boundary` | Model a 256-byte RX FIFO, Data Ready/interrupt status, and rejection of byte 257. |
| `T2_F3_03` | F3 | `test_invalid_vmid_console_syscall` | A local mock treats VMIDs 0 and 99 as invalid; it does not call the syscall. The documented [ABI](src/syscall_abi.zig) instead says VMID 0 defaults to 1, so that expectation requires reconciliation. |
| `T2_F3_04` | F3 | `test_console_scrollback_boundary` | Exercise top and bottom scrollback clamps in the UI model. |
| `T2_F3_05` | F3 | `test_special_ascii_control_injection` | Insert Ctrl-C `0x03`, Ctrl-D `0x04`, CR `0x0D`, ESC `0x1B`, and NUL `0x00` directly into the modeled FIFO; the syscall pipeline is not exercised. |
| `T2_F4_01` | F4 | `test_single_core_smp1_rejection_or_upgrade` | A local model promotes `SMP=1` to 2; no real profile is invoked. |
| `T2_F4_02` | F4 | `test_missing_kvm_fallback_tcg` | Model `REQUIRE_KVM=0` selecting `-accel tcg -cpu max,vmx=on`; the historical timeout-adjustment expectation is not exercised and no QEMU is started. |
| `T2_F4_03` | F4 | `test_partial_milestone_timeout_failure` | Match a partial literal log and identify the missing guest-2 marker; actual timeout and exit code 1 are not exercised. |
| `T2_F4_04` | F4 | `test_stale_monitor_socket_cleanup` | Remove dummy files in a temporary directory; real monitor socket and PID cleanup are not exercised. |
| `T2_F4_05` | F4 | `test_post_flush_pass_detection` | Compare simulated pre- and post-flush strings; no QEMU termination or serial flush occurs. |

### Tier 3: Modeled Cross-Feature Combinations (6 cases)

| Test ID | Interaction | Historical Case Name | Expected Contract / Model Check |
|---------|-------------|----------------|--------------------------------|
| `T3_PAIR_01` | R1 + R2 | `test_pair_r1_ept_and_r2_smp` | Combine model roots and sequential core selections; actual concurrent EPT isolation is an expected contract. |
| `T3_PAIR_02` | R1 + R3 | `test_pair_r1_ept_and_r3_console` | Compare separate UART model buffers; this does not establish that real EPT isolation guarantees independent logs. |
| `T3_PAIR_03` | R2 + R3 | `test_pair_r2_smp_and_r3_console` | Model UI switching and separate UART RX input; no live guests or concurrent VM-exits occur. |
| `T3_PAIR_04` | R1 + R4 | `test_pair_r1_ept_and_r4_smoke` | Match two EPT initialization markers in a literal log, not the real smoke profile. |
| `T3_PAIR_05` | R2 + R4 | `test_pair_r2_smp_and_r4_smoke` | Match core-0 and core-1 vmlaunch markers in a literal log; concurrent launch is not demonstrated. |
| `T3_PAIR_06` | R3 + R4 | `test_pair_r3_console_and_r4_smoke` | Match a simulated UI switch marker; no monitor keys are injected. |

### Tier 4: Simulated Operational Scenarios (4 cases)

| Test ID | Historical Scenario Name | Intended Scenario / Actual Simulation |
|---------|---------------|------------------------------------------|
| `T4_SCEN_01` | `test_scenario_dual_guest_concurrent_boot` | Intended: two cores, distinct EPT roots, concurrent MicroVM launch, and `Catenary OS Guest Init: SUCCESS` / `guest_rootfs: init started` for both. Actual simulation selects model threads and matches a literal boot trace; no OS or guest boots. |
| `T4_SCEN_02` | `test_scenario_interactive_operator_session` | Intended: switch with `[F6]`/`[F8]`, send `ps`, `uname`, and `cat /etc/os-release`, and obtain isolated responses. Actual simulation injects `uname -r` and `ps` into UART models and writes predetermined responses; `cat` is not exercised. |
| `T4_SCEN_03` | `test_scenario_heavy_serial_burst_and_wraparound` | Intended: >10 KB bursts from two concurrent guests, 4KB wrap, unmangled COM1 tags, and no core/spinlock deadlock. Actual simulation sequentially writes byte bursts to two UART models and compares their 4096-byte tails; it does not check COM1 or deadlocks. |
| `T4_SCEN_04` | `test_scenario_lifecycle_stop_start_and_recovery` | Intended: stop VM 1 while VM 2 continues on AP Core 1, switch console, and restart/rebind VM 1. Actual simulation manually changes model thread and console state, then selects model threads; no real lifecycle or recovery is exercised. |

---

## 5. Historical Expected-Output Derivation

The following are reference assumptions and intended interface values, not proof that each case checks the full specification or that the implementation conforms. In particular, the dictionary-backed EPT model is not a hardware page-table walk and does not establish hardware permission enforcement.

1. **Intel 64 SDM Vol 3C Chapter 28 (EPT)**:
   - 4-level translation equations:
     $$\text{PML4E Index} = (\text{GPA} \gg 39) \ \& \ 0\text{x}1\text{FF}$$
     $$\text{PDPTE Index} = (\text{GPA} \gg 30) \ \& \ 0\text{x}1\text{FF}$$
     $$\text{PDE Index} = (\text{GPA} \gg 21) \ \& \ 0\text{x}1\text{FF}$$
     $$\text{PTE Index} = (\text{GPA} \gg 12) \ \& \ 0\text{x}1\text{FF}$$
     $$\text{HPA} = (\text{PTE Base}) \mid (\text{GPA} \ \& \ 0\text{xFFF})$$
   - 2 MiB Large Page translation (when PDE Bit 7 PS=1):
     $$\text{HPA} = (\text{PDE Base} \ \& \ \sim 0\text{x}1\text{FFFFF}) \mid (\text{GPA} \ \& \ 0\text{x}1\text{FFFFF})$$
2. **National Semiconductor 16550A UART Specification**:
   - LSR Bit 0: Data Ready (DR) = 1 when RX FIFO count > 0; 0 when count == 0.
   - LSR Bit 5: Transmitter Holding Register Empty (THRE) = 1.
   - LSR Bit 6: Transmitter Empty (TEMT) = 1.
   - IER Bit 0: Received Data Available Interrupt Enable (ERBFI).
   - IIR: 0x04 when RDA interrupt is pending, 0x02 for THRE, 0x01 for no interrupt.
3. **Intended Catenary OS Interface Contracts ([PROJECT.md](PROJECT.md))**:
   - `SYS_GET_VM_CONSOLE_LOG = 28`, `SYS_VM_CONSOLE_INJECT = 29`.
   - `Pane.guest_console = 3`, `DMA_CONSOLE_SLOT = 3`.
   - Key bindings: `F6` (focus console), `F7` (previous VM), `F8` (next VM), `C`/`Enter` (VM manager console jump).
   - Dual-path TX prefix: `[vm<id>] `.
   - Milestone strings in `test_qemu.sh`.

---

## 6. Historical Adversarial Targets

These are expected resilient behaviors, not verified system results or a claim that every input below is exercised by the 50 historical cases. For example, the registry case uses 50 Python-locked registrations, not 100 operations against the kernel spinlock.

| Adversarial Vector | Input / Condition | Target Resilient Behavior |
|--------------------|-------------------|-----------------------------|
| **NUL Byte Injection** | Inject byte `0x00` via console injection | Stored in RX FIFO, delivered to guest UART without truncating buffer or causing string null-termination bugs. |
| **Syscall Keepalive Dot Flood** | Serial keepalive emits thousands of `.` | Pattern matcher ignores interleaved dots and reliably detects milestones. |
| **Buffer Overflow Flooding** | Send 65,536 bytes into 4096-byte TX buffer | Head and tail wrap around modulo 4096 without heap corruption, page fault, or negative indexing. |
| **Invalid Core Affinity** | Assign `pinned_cpu = 255` on a 2-core system | Thread is never scheduled on online cores (0 or 1), preventing out-of-bounds core execution. |
| **Concurrent Spinlock Contention** | 100 concurrent threads modifying registry | Spinlock serializes access, maintaining consistent state without race-induced memory corruption. |

---

## 7. Available Test Execution

The historical Python runner and `tests/` tree above are not included in this checkout. Run the existing Zig tests and QEMU profiles documented in [SETUP.md](docs/SETUP.md); report host unit tests, live QEMU results, and physical-host evidence separately.

```bash
zig build test-kernel --summary all
SMOKE_PROFILE=phase9 ./test_qemu.sh
```

The current `phase12` profile checks rejection of incomplete VM snapshot and restore operations, not successful capture or recovery.

---

Future acceptance criteria are maintained in [PROJECT.md](PROJECT.md#plan-acceptance).
