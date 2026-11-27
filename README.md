# CPAEP 2026-2027 Project: Flex GeMM/GeMV Accelerator

A 512-multiplier accelerator for the six GeMM and GeMV workloads of the
CPAEP project, built on the course template (KU Leuven).

## Running our design

On an ESAT machine (Rocky Linux 8), from the repository root:

```bash
source ./questa_setup.sh
make TEST_MODULE=tb_flex_accelerator questasim-run        # command line
make TEST_MODULE=tb_flex_accelerator questasim-run-gui    # GUI + waveforms
```

The testbench runs, in one simulation and with a single reset:
- the six project workloads (scored),
- seven corner cases (odd K, single tile, drain stalls, 1 and 3 GeMV
  groups, partial GeMV block, GeMM after GeMV).

It checks every output against a golden model and prints a table with
cycles, energy, bytes moved, MAC/byte and MAC/cycle per case, followed by
the score, the area and the number of bank read/write conflicts.

Random extra sizes can be added with plusargs (after one `make` run has
compiled the `work` library):

```bash
vsim -c work.tb_flex_accelerator +random=40 +seed=7 -do "run -all; quit -f"
```

### Coverage

```bash
./scripts/coverage.sh
```

Runs three stages (6 workloads, + 7 corner cases, + 160 random sizes),
prints the coverage per stage for the accelerator (`i_dut`) and writes a
browsable HTML report to `cov/html/index.html`.

### Report

The report source is in `report/` (`main.tex` + `figs/`). Build it with
`cd report && make`, or upload `main.tex` and `figs/` to Overleaf.

### Expected results

| Case   | M    | K    | N  | Cycles | Theoretical floor |
|--------|------|------|----|--------|-------------------|
| GeMM 1 | 64   | 64   | 32 | 273    | 256 (compute)     |
| GeMM 2 | 64   | 128  | 32 | 529    | 512 (compute)     |
| GeMM 3 | 64   | 576  | 32 | 2321   | 2304 (compute)    |
| GeMV 1 | 1536 | 576  | 1  | 6989   | 6965 (bandwidth)  |
| GeMV 2 | 3072 | 1024 | 1  | 24767  | 24680 (bandwidth) |
| GeMV 3 | 2816 | 2048 | 1  | 45319  | 45160 (bandwidth) |

Score (mean cycles/MAC over the six cases): 0.0049499. Area: 2080 units.

### Design in short

- **PE array:** 16 x 16 `general_mac_pe` with `NumInputs = 2`
  (256 PEs, 512 multipliers), output stationary.
- **Memory:** 8 SRAM banks of 128 bits (1024 bits = 128 B per cycle in
  total). Bank widths are fixed; only the role of each bank depends on the
  mode.
  - GeMM: banks 0-1 read A, banks 2-3 read B, banks 4-7 write C.
  - GeMV: all 8 banks read A (the full 128 B per cycle), then x and y use
    the same banks at a separate address range.
- **Shadow registers (256 x 32 bit):** a finished GeMM tile is copied in one
  cycle and written to banks 4-7 while the next tile computes.
- **GeMV groups:** the array is split into 4 groups of 64 PEs that take
  turns on one 128 B chunk of x, so x is read once per 256 rows.

### Files

| File | Content |
|------|---------|
| `rtl/flex/flex_pkg.sv` | Shared constants: bank geometry, array shape, address map |
| `rtl/flex/flex_datapath.sv` | PE array, input router, x register, shadow registers, write mux |
| `rtl/flex/flex_controller.sv` | FSM, loop counters, address generation, shadow drain engine |
| `rtl/flex/flex_accelerator_top.sv` | Controller + datapath |
| `tb/tb_flex_accelerator.sv` | Testbench: data packing, golden model, checks, report |
| `flists/tb_flex_accelerator.flist` | File list for the simulation |

The memory model (`rtl/common/single_port_memory.sv`) and the MAC PE
(`rtl/gemm/general_mac_pe.sv`) are the unmodified course files.

---

# Course template (baseline 1-MAC design)
- This project template is for the CPAEP class for the AY 2025-2026 in KU Leuven
- This template serves as a base repository for running RTL simulations.
- Preferrably, setup your work in a linux subsystem with Questasim tool.
- Please use the ESAT computers for this exercise.

# Quick Start
You can run the testbenches with Questasim or with Verilator. Both run the same testbench and should give the same result.

## Questasim
We already prepared the entire Questasim simulation setup for you. Simply invoke the command below to run a simulation without GUI.

```bash
make TEST_MODULE=tb_one_mac_gemm questasim-run
```

To run with a GUI do:

```bash
make TEST_MODULE=tb_one_mac_gemm questasim-run-gui
```

In either case, you should see a log that ends with:

```bash
Some long log of the previous tests.
...
# ==================================================================
#  RESULTS
# ------------------------------------------------------------------
#  Case     |    M    K    N |   Cycles |       Energy | Check
# ------------------------------------------------------------------
#  GeMM 1   |    4   64   16 |     4096 |       151524 | PASS
#  GeMM 2   |   16   64    4 |     4096 |       151532 | PASS
#  GeMM 3   |   32   32   32 |    32768 |      1244801 | PASS
#  GeMV 1   |   32   32    1 |     1024 |        38908 | PASS
#  GeMV 2   |   64   32    1 |     2048 |        77819 | PASS
#  GeMV 3   |   64   64    1 |     4096 |       151477 | PASS
# ------------------------------------------------------------------
#  Area: 4 area units
# ==================================================================
#
# All 6 cases passed!
# ** Note: $finish    : tb/tb_one_mac_gemm.sv(345)
#    Time: 482166 ns  Iteration: 0  Instance: /tb_one_mac_gemm
# End time: 14:07:31 on Nov 23,2026, Elapsed time: 0:00:02
# Errors: 0, Warnings: 1
```

## Verilator
Verilator runs in this project. You need to download it at this [link](https://verilator.org/guide/latest/install.html).

Inside the repo run:

```bash
make TEST_MODULE=tb_one_mac_gemm all
./bin/tb_one_mac_gemm
```

The build puts the simulation binary in `bin/`. The `make` target does not track changes to your source files, so delete the old binary before you rebuild:

```bash
rm -f bin/tb_one_mac_gemm
make TEST_MODULE=tb_one_mac_gemm all
```

You should see a log that ends with:

```bash
Some long log of the previous tests.
...
==================================================================
 RESULTS
------------------------------------------------------------------
 Case     |    M    K    N |   Cycles |       Energy | Check
------------------------------------------------------------------
 GeMM 1   |    4   64   16 |     4096 |       151532 | PASS
 GeMM 2   |   16   64    4 |     4096 |       151477 | PASS
 GeMM 3   |   32   32   32 |    32768 |      1244951 | PASS
 GeMV 1   |   32   32    1 |     1024 |        38909 | PASS
 GeMV 2   |   64   32    1 |     2048 |        77816 | PASS
 GeMV 3   |   64   64    1 |     4096 |       151546 | PASS
------------------------------------------------------------------
 Area: 4 area units
==================================================================

All 6 cases passed!
- tb/tb_one_mac_gemm.sv:345: Verilog $finish
- S i m u l a t i o n   R e p o r t: Verilator 5.024 2024-04-05
- Verilator: $finish at 482ns; walltime 0.053 s; speed 0.000 s/s
```