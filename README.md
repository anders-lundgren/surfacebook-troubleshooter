# Surface Book 2 dGPU Disconnect Troubleshooter

A hypothesis-driven diagnostic runbook for a **Microsoft Surface Book 2** whose discrete
GPU (**NVIDIA GeForce GTX 1060**) disconnects within seconds of launching a
dGPU-dependent application on **Windows 11**. The dual-boot **Windows 10** partition runs
the same workloads without failure and serves as the **known-good baseline** for every
comparison.

The runbook is written for a software engineer who is not a Windows-internals specialist
and who treats this machine as critical daily-driver infrastructure. It prefers
observational, reversible steps first, gates any risky action behind a recovery path, and
couples each confirmed root-cause hypothesis (H1–H5) with a documented fix or mitigation.
Evidence is gathered using only built-in Windows tooling (Event Viewer, Reliability
Monitor, Device Manager, powercfg, driver inspection) — no third-party software.

## Where the spec lives

The full specification (requirements, design, tasks, and the reproduction-harness
write-up) is under:

```
.kiro/specs/surface-book-2-dgpu-disconnect/
├── requirements.md      # EARS requirements and glossary
├── design.md            # diagnostic strategy, discriminator, per-hypothesis fixes
├── tasks.md             # ordered, reversible-first implementation plan
└── repro-harness.md     # explanation + run instructions for the harness script
```

## Running the reproduction harness

The single deterministic provocation is a scripted launch of Blender 2.93 with its
default scene:

```
scripts/repro-harness.ps1
```

Run it from an **elevated PowerShell** (Run as administrator) on the **Windows 11**
partition, following the step-by-step run instructions in
`.kiro/specs/surface-book-2-dgpu-disconnect/repro-harness.md`. The script installs
nothing, changes no drivers/firmware/OS config, and appends a timestamped outcome block
(with a classification hint) to `dgpu-repro-log.txt` on your Desktop.

## Baseline

**Windows 10 is the known-good baseline.** The same harness is expected to run cleanly on
the Windows 10 partition, so Windows 10 remains the pragmatic fallback for dGPU work until
a compatible Windows 11 build/driver pairing is confirmed.
