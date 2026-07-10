# Requirements Document

## Introduction

This document specifies a hypothesis-driven diagnostic and remediation plan for a Microsoft Surface Book 2 whose discrete GPU (NVIDIA GeForce GTX 1060) disconnects within seconds of launching a dGPU-dependent application on Windows 11. The same machine runs identical workloads without failure on its dual-boot Windows 10 partition, which serves as a controlled known-good baseline.

The plan is intended for a software engineer who is not a Windows-internals specialist and who depends on this machine as critical daily-driver infrastructure. Accordingly, every diagnostic and remediation step must be explicit and must prefer reversible and observational actions before riskier ones. No external backup solution is available, and both disk partitions sit at approximately 90% occupancy, so a full data backup of either partition is not possible. The plan therefore relies on a dual-boot recovery model: because the machine dual-boots Windows 11 and Windows 10 on separate partitions, only one partition needs to remain functional to retain access to data. Any action that could compromise both partitions simultaneously - whole-disk operations, partition-table changes, changes to the shared boot manager or EFI System Partition, and UEFI/firmware flashing - is forbidden and out of scope. Partition-scoped risky actions remain permitted because the intact other partition is the safety net, and they are gated behind a best-effort Windows System Restore point (where free disk space permits) plus a documented per-step reversal.

The plan combines diagnosis and remediation in a single deliverable: for each hypothesis that is confirmed, the plan documents the corresponding fix or mitigation. Evidence is gathered exclusively with tooling built into Windows (Event Viewer, Reliability Monitor, Device Manager, powercfg, and driver-version inspection); no third-party software may be installed. A scripted launch of Blender 2.93 (with its default scene or a heavy `.blend` file) is used as the deterministic reproduction of the failure. The failure manifests in two observed modes: (1) dGPU disconnection within seconds of launching a dGPU-dependent application, and (2) a full system BSOD with stop code **DRIVER_POWER_STATE_FAILURE (0x9F)** when a heavy GPU workload is opened. The latter was observed on 2026-07-10 when a complex `.blend` scene was loaded after Blender started normally with the default scene. Both modes occur exclusively on Windows 11; three consecutive harness runs on Windows 10 (build 19045) produced no failures, confirming the Win10 baseline as known-good.

This repository is intentionally public. The diagnostic evidence artifacts (Event Viewer / .evtx exports, powercfg dumps, battery reports, energy reports, and the Reproduction_Harness log dgpu-repro-log.txt) commonly embed personally identifiable information such as the computer name, the Windows user account name in file paths, and hardware or battery serial numbers. Accordingly, raw evidence is kept outside the repository working copy by default, any committed content is sanitized of PII, no credentials or secrets are committed, and all repository content must be able to withstand public review.

## Glossary

- **Diagnostic_Plan**: The complete set of ordered diagnostic and remediation procedures defined by this document.
- **Target_Machine**: The affected Surface Book 2 running Windows 11, comprising a detachable tablet section and a base section that houses the discrete GPU.
- **dGPU**: The discrete NVIDIA GeForce GTX 1060 graphics processor located in the Target_Machine base section.
- **Windows_11_Environment**: The Windows 11 partition of the Target_Machine on which the dGPU disconnection failure occurs.
- **Windows_10_Baseline**: The dual-boot Windows 10 partition of the Target_Machine that runs the same workloads without failure and is used as the known-good reference for comparison.
- **Reproduction_Harness**: A scripted procedure that launches Blender 2.93 with its default scene to deterministically provoke the dGPU disconnection failure.
- **Disconnection_Event**: The observed failure in which the dGPU stops responding, is removed, or reports an error within seconds of a dGPU-dependent application launch. In its most severe form, the system may BSOD with DRIVER_POWER_STATE_FAILURE (stop code 0x9F) when a heavy GPU workload exceeds the power-state transition tolerance.
- **Built_In_Tooling**: Diagnostic utilities included with Windows, limited to Event Viewer, Reliability Monitor, Device Manager, powercfg, and Windows-native driver-version inspection.
- **Baseline_Comparison**: A documented difference (diff) between the Windows_11_Environment and the Windows_10_Baseline across driver versions, power policy, PCIe and hot-plug settings, and event logs.
- **Recovery_Point**: The dual-boot recovery guarantee that a Risky_Step must not violate. It does NOT depend on an external or full data backup (none is available, and both partitions are approximately 90% full). A valid Recovery_Point consists of all of the following: (a) the Other_Partition remaining independently bootable and able to access its data, (b) a Windows System Restore point on the affected partition where free disk space permits (best-effort, not mandatory), and (c) a documented per-step reversal procedure for the action being performed.
- **Other_Partition**: The dual-boot partition that is NOT the target of a given Risky_Step. For a Risky_Step performed on the Windows_11_Environment, the Other_Partition is the Windows_10_Baseline, and vice versa. The Other_Partition serves as the safety net that retains data access if the affected partition is damaged.
- **System_Restore_Point**: A Windows System Restore snapshot of operating-system and configuration state on a single partition, created on a best-effort basis where free disk space permits, that allows the affected partition to be rolled back without affecting the Other_Partition.
- **Reversible_Step**: A diagnostic or remediation action whose effect can be fully undone by the User without data loss or firmware change.
- **Risky_Step**: A partition-scoped diagnostic or remediation action that changes drivers or operating-system state on a single partition in a way that is not trivially reversible - including clean driver reinstallation and operating-system configuration changes - but that cannot compromise the Other_Partition and is reversible within the affected partition.
- **Forbidden_Action**: An action that is prohibited and out of scope because it could compromise both partitions simultaneously or cause irreversible damage that no Recovery_Point can undo. Forbidden_Actions include whole-disk operations, partition-table changes, modifications to the shared boot manager or EFI System Partition that could break booting either operating system, and UEFI/firmware flashing (bricking risk affects both partitions).
- **Evidence_Artifact**: Any captured diagnostic output produced by the Diagnostic_Plan, including Event Viewer / .evtx exports, powercfg dumps, battery reports, energy reports, and the Reproduction_Harness log (dgpu-repro-log.txt).
- **PII**: Personally identifiable or environment-identifying information that may be embedded in an Evidence_Artifact, including the computer name, Windows user account name (including in file paths), and hardware or battery serial numbers.
- **TDR**: Timeout Detection and Recovery, the Windows mechanism that detects and attempts to recover a GPU that stops responding within a configured delay.
- **Hypothesis**: A candidate root-cause statement (H1 through H5) that the Diagnostic_Plan tests using the Reproduction_Harness.
- **User**: The software engineer operating the Target_Machine who executes the Diagnostic_Plan.

## Requirements

### Requirement 1: Deterministic reproduction harness

**User Story:** As the User, I want a scripted, repeatable way to trigger the failure, so that every hypothesis is tested against the same deterministic provocation.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a Reproduction_Harness that launches Blender 2.93 with its default scene on the Windows_11_Environment, and SHALL support an optional heavy `.blend` file parameter to provoke the load-dependent failure path.
2. THE Diagnostic_Plan SHALL specify the Reproduction_Harness as the single provocation used to test every Hypothesis.
3. WHEN the Reproduction_Harness is executed on the Windows_11_Environment, THE Diagnostic_Plan SHALL define the observable criteria that classify the outcome as a Disconnection_Event, including a full system BSOD (DRIVER_POWER_STATE_FAILURE, stop code 0x9F) as the most severe classification.
4. THE Diagnostic_Plan SHALL specify the Reproduction_Harness as a scripted procedure that the User can invoke without manual interaction beyond starting the script.
5. THE Diagnostic_Plan SHALL record that the Disconnection_Event is reproducible on every execution of the Reproduction_Harness on the Windows_11_Environment prior to remediation. (Note: the default scene may not trigger the failure on every run; the heavy-file provocation is more reliable.)
6. THE Diagnostic_Plan SHALL record the observed DRIVER_POWER_STATE_FAILURE (stop code 0x9F) BSOD as evidence that the failure is power-state-transition related and load-dependent.

### Requirement 2: Evidence capture with built-in tooling only

**User Story:** As the User, I want all evidence gathered with tools already on the machine, so that I avoid introducing new variables or software onto critical infrastructure.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL collect all diagnostic evidence using only Built_In_Tooling.
2. THE Diagnostic_Plan SHALL prohibit installation of third-party software as part of any diagnostic or remediation step.
3. WHEN a Disconnection_Event occurs, THE Diagnostic_Plan SHALL direct the User to capture the corresponding Event Viewer entries and Reliability Monitor records.
4. WHEN the User inspects the dGPU in Device Manager, THE Diagnostic_Plan SHALL direct the User to record the reported device status and any Device Manager error code.
5. THE Diagnostic_Plan SHALL direct the User to record the active power configuration using powercfg.
6. THE Diagnostic_Plan SHALL direct the User to record the installed dGPU driver version using Windows-native driver-version inspection.

### Requirement 3: Windows 10 known-good baseline comparison

**User Story:** As the User, I want to diff the failing Windows 11 environment against the working Windows 10 partition, so that I can isolate what differs between a failing and a known-good configuration.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL use the Windows_10_Baseline as the known-good reference for all Baseline_Comparison activities.
2. THE Diagnostic_Plan SHALL produce a Baseline_Comparison of dGPU driver versions between the Windows_11_Environment and the Windows_10_Baseline.
3. THE Diagnostic_Plan SHALL produce a Baseline_Comparison of power policy between the Windows_11_Environment and the Windows_10_Baseline.
4. THE Diagnostic_Plan SHALL produce a Baseline_Comparison of PCIe and hot-plug settings between the Windows_11_Environment and the Windows_10_Baseline.
5. THE Diagnostic_Plan SHALL produce a Baseline_Comparison of event logs between the Windows_11_Environment and the Windows_10_Baseline.
6. WHEN the Reproduction_Harness is executed on the Windows_10_Baseline, THE Diagnostic_Plan SHALL direct the User to record whether a Disconnection_Event occurs so that the baseline remains verified as known-good.
7. (CONFIRMED 2026-07-10) The Reproduction_Harness was executed 3 consecutive times on the Windows_10_Baseline (build 19045, driver 31.0.15.3742). All 3 runs returned `No Disconnection_Event`. The Win10 baseline is verified known-good.

### Requirement 4: Reversible-first ordering

**User Story:** As the User, I want low-risk and reversible steps performed first, so that I minimize risk to my daily-driver machine before attempting anything harder to undo.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL order all steps so that every Reversible_Step is presented before any Risky_Step.
2. THE Diagnostic_Plan SHALL classify each diagnostic and remediation step as exactly one of a Reversible_Step, a Risky_Step, or a Forbidden_Action.
3. THE Diagnostic_Plan SHALL classify observational and evidence-capture steps as Reversible_Steps.
4. THE Diagnostic_Plan SHALL classify clean driver reinstallation and operating-system configuration changes that are scoped to a single partition as Risky_Steps.
5. THE Diagnostic_Plan SHALL classify UEFI/firmware flashing, whole-disk operations, partition-table changes, and modifications to the shared boot manager or EFI System Partition as Forbidden_Actions.
6. THE Diagnostic_Plan SHALL exclude every Forbidden_Action from the ordered steps.

### Requirement 5: Dual-boot recovery model and gating for risky actions

**User Story:** As the User, I have no external backup and both partitions are approximately 90% full, so I want risky actions gated behind a dual-boot recovery guarantee and irreversible actions forbidden outright, so that I never risk losing access to my data.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL adopt a Recovery_Point that does NOT depend on an external or full data backup of either partition.
2. THE Diagnostic_Plan SHALL uphold the invariant that no action compromises the ability to boot and access data on both partitions simultaneously.
3. IF a step is classified as a Risky_Step, THEN THE Diagnostic_Plan SHALL require a verified Recovery_Point to exist before the step is performed.
4. WHEN the User is about to perform a Risky_Step, THE Diagnostic_Plan SHALL direct the User to confirm the Other_Partition boots independently and can access its data before the step proceeds.
5. WHEN the User is about to perform a Risky_Step and free disk space on the affected partition permits, THE Diagnostic_Plan SHALL direct the User to create a System_Restore_Point on the affected partition on a best-effort basis.
6. IF free disk space does not permit creating a System_Restore_Point on the affected partition, THEN THE Diagnostic_Plan SHALL direct the User to proceed only when the Other_Partition safety net and a documented per-step reversal are both in place.
7. THE Diagnostic_Plan SHALL specify, for each Risky_Step, a documented per-step reversal procedure that undoes the step within the affected partition.
8. IF an action is classified as a Forbidden_Action, THEN THE Diagnostic_Plan SHALL prohibit that action and SHALL exclude it from every diagnostic and remediation step.
9. THE Diagnostic_Plan SHALL enumerate the Forbidden_Actions so that the User can recognize and avoid them.

### Requirement 5A: Phase 0 - establish and verify the dual-boot recovery invariant

**User Story:** As the User, I want an explicit Phase 0 that establishes my recovery guarantee before any change, so that I begin remediation only after confirming that data access survives damage to one partition.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a Phase 0 that establishes and verifies the dual-boot recovery invariant before any Risky_Step is performed.
2. WHEN Phase 0 is executed, THE Diagnostic_Plan SHALL direct the User to confirm that the Other_Partition boots independently and can access its data.
3. WHEN Phase 0 is executed, THE Diagnostic_Plan SHALL direct the User to confirm or allocate free disk space sufficient to create a System_Restore_Point on the affected partition where possible.
4. WHEN Phase 0 is executed, THE Diagnostic_Plan SHALL enumerate the Forbidden_Actions that are prohibited for the remainder of the Diagnostic_Plan.
5. THE Diagnostic_Plan SHALL NOT require creation or verification of an external or full data backup during Phase 0.

### Requirement 6: Hypothesis H1 - power delivery to the dGPU

**User Story:** As the User, I want to test whether insufficient power delivery causes the disconnect, so that I can confirm or rule out a power-related root cause and apply the matching fix.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a test that evaluates whether battery or power delivery to the dGPU is insufficient during execution of the Reproduction_Harness.
2. THE Diagnostic_Plan SHALL specify the Built_In_Tooling evidence that confirms or refutes Hypothesis H1.
3. WHEN Hypothesis H1 is confirmed, THE Diagnostic_Plan SHALL document the corresponding remediation for insufficient power delivery to the dGPU.
4. THE Diagnostic_Plan SHALL specify the measurable observation that distinguishes a power-delivery Disconnection_Event from other Hypotheses.

### Requirement 7: Hypothesis H2 - physical base-to-tablet connection

**User Story:** As the User, I want to test whether a bad physical connection between the base and tablet causes the disconnect, so that I can confirm or rule out a hardware-seating root cause and apply the matching fix.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a test that evaluates whether the physical connection between the Target_Machine base section and tablet section is faulty during execution of the Reproduction_Harness.
2. THE Diagnostic_Plan SHALL classify the physical reconnection and reseating test as a Reversible_Step.
3. THE Diagnostic_Plan SHALL specify the Built_In_Tooling evidence that confirms or refutes Hypothesis H2.
4. WHEN Hypothesis H2 is confirmed, THE Diagnostic_Plan SHALL document the corresponding remediation for the faulty base-to-tablet connection.

### Requirement 8: Hypothesis H3 - non-certified drivers

**User Story:** As the User, I want to test whether non-certified NVIDIA drivers cause the disconnect, so that I can confirm or rule out a driver-certification root cause and apply the matching fix.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL compare the installed dGPU driver against the Surface Book certified driver using the Baseline_Comparison from the Windows_10_Baseline.
2. THE Diagnostic_Plan SHALL specify the Built_In_Tooling evidence that confirms or refutes Hypothesis H3.
3. WHEN Hypothesis H3 is confirmed, THE Diagnostic_Plan SHALL document the corresponding remediation that installs the Surface Book certified driver.
4. IF the remediation for Hypothesis H3 requires clean driver reinstallation, THEN THE Diagnostic_Plan SHALL classify that remediation as a Risky_Step gated by a Recovery_Point.

### Requirement 9: Hypothesis H4 - Windows 11 build incompatibility with the certified driver

**User Story:** As the User, I want to test whether current Windows 11 builds are incompatible with the last Surface Book certified driver, so that I can confirm or rule out an OS-driver compatibility root cause and apply the matching mitigation.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a test that evaluates whether the Windows_11_Environment build is incompatible with the last Surface Book certified dGPU driver version.
2. THE Diagnostic_Plan SHALL record the Windows_11_Environment build identifier and the certified driver version as evidence for Hypothesis H4.
3. THE Diagnostic_Plan SHALL use the Windows_10_Baseline driver-and-build combination as the reference that demonstrates a working configuration.
4. WHEN Hypothesis H4 is confirmed, THE Diagnostic_Plan SHALL document the corresponding mitigation for the Windows 11 build and certified driver incompatibility.

### Requirement 10: Hypothesis H5 - GPU timeout and recovery path

**User Story:** As the User, I want to test whether a GPU timeout/hang-and-recover path is involved, so that I can understand the failure mechanism surfaced by the inconclusive TDR experiment.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL define a test that evaluates whether a dGPU timeout and recovery (TDR) path is triggered during execution of the Reproduction_Harness.
2. THE Diagnostic_Plan SHALL specify the Event Viewer evidence that indicates a TDR event associated with the Disconnection_Event.
3. WHEN Hypothesis H5 is confirmed, THE Diagnostic_Plan SHALL document the corresponding mitigation for the dGPU timeout and recovery behavior.
4. THE Diagnostic_Plan SHALL distinguish a TDR-related Disconnection_Event from a hard device removal in the recorded evidence.

### Requirement 11: Recording prior inconclusive TDR-delay evidence

**User Story:** As the User, I want the prior inconclusive TDR-delay attempt documented, so that the plan does not blindly re-prescribe a change that already produced unclear results.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL record that a TDR-delay registry modification was previously attempted with inconclusive results.
2. THE Diagnostic_Plan SHALL record that the TDR-delay modification initially appeared to delay the Disconnection_Event but did not clearly prevent it.
3. THE Diagnostic_Plan SHALL NOT re-prescribe the TDR-delay registry modification without a defined measurement that determines whether the modification affects the Disconnection_Event.
4. WHERE the Diagnostic_Plan revisits the TDR-delay modification, THE Diagnostic_Plan SHALL define the observable criteria that classify the result as conclusive.

### Requirement 12: Explicit guidance for a non-Windows-specialist user

**User Story:** As a software engineer who is not a Windows-internals specialist, I want every step written explicitly, so that I can execute the plan on my critical machine without assuming prior Windows-internals knowledge.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL express each diagnostic and remediation step as explicit instructions that do not assume Windows-internals expertise.
2. WHERE a step references a Built_In_Tooling utility, THE Diagnostic_Plan SHALL specify how the User opens and operates that utility.
3. THE Diagnostic_Plan SHALL state the expected observation for each step so that the User can determine the outcome without further interpretation.
4. THE Diagnostic_Plan SHALL treat the Target_Machine as critical daily-driver infrastructure by presenting Reversible_Steps before Risky_Steps, gating Risky_Steps behind the dual-boot Recovery_Point model, and excluding every Forbidden_Action.

### Requirement 13: Coupled diagnosis and remediation

**User Story:** As the User, I want each confirmed cause paired with its fix in one plan, so that diagnosis directly leads to a documented remediation.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL contain both diagnostic procedures and remediation procedures in a single deliverable.
2. WHEN any Hypothesis is confirmed, THE Diagnostic_Plan SHALL provide a documented remediation or mitigation mapped to that Hypothesis.
3. IF a Hypothesis is refuted by the captured evidence, THEN THE Diagnostic_Plan SHALL direct the User to proceed to the next Hypothesis in the reversible-first order.
4. THE Diagnostic_Plan SHALL reference the NVIDIA GeForce forum thread and the Microsoft Learn answer thread as external evidence sources for the Disconnection_Event.

### Requirement 14: Public-repository evidence hygiene

**User Story:** As the User, I want the repository to remain safe for public review, so that publishing this diagnostic plan exposes no PII, credentials, or secrets.

#### Acceptance Criteria

1. THE Diagnostic_Plan SHALL store raw Evidence_Artifacts outside the repository working copy by default, in a location such as the User Desktop.
2. THE Diagnostic_Plan SHALL prohibit committing any Evidence_Artifact that contains PII to the repository.
3. IF an Evidence_Artifact is committed to the repository, THEN THE Diagnostic_Plan SHALL require that the Evidence_Artifact first be sanitized to redact PII, including the computer name, the Windows user account name, and hardware or battery serial numbers.
4. THE Diagnostic_Plan SHALL prohibit committing any credential, token, or secret to the repository.
5. WHEN the User prepares repository content for commit, THE Diagnostic_Plan SHALL direct the User to verify that the content contains no PII, credentials, or secrets.
6. THE Diagnostic_Plan SHALL require that all committed repository content can withstand public review.
