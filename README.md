# g3core

An open 32-bit PowerPC core (G3/750-class), with the long-term goal of booting
classic Mac OS 9 on an FPGA. The design target is "what Mac OS accepts as a G3",
not a clone of the real 750's out-of-order microarchitecture.

## Status: phases 2 and 3 done; phase 4 (hardware realism) started

An unmodified Linux 6.8 kernel (plus a 90-line platform file, see `linux/`)
boots on the pipelined core in simulation, mounts its initramfs, runs a small
user-space program that makes system calls and sleeps on the timer, and powers
off: about 21 million instructions and 41 million cycles. The user program
also uses floating point, which exercises the kernel's lazy FPU switching. The console log is in `docs/linux-boot.log`. `make linux-test`
boots the same image on QEMU's 750 and on the pipeline, compares what user
space printed, and then runs the whole boot with the pipeline and the
reference core in lockstep (22.8 million steps match).

Two cores share one execute unit (`rtl/ppc_exec.sv`), so they implement
identical instruction semantics:

- `rtl/ppc_core.sv`: single-cycle reference core (stage 0), easy to read, the golden RTL model
- `rtl/ppc_pipe.sv`: 6-stage in-order pipeline (F1/F2/ID/EX/MEM/WB) with full
  forwarding, a load-use interlock, branch prediction and a sequencer for
  multi-step instructions. It fetches two instructions per cycle into a
  four-entry queue and can execute two per cycle (see "Two instructions per
  cycle" below)
- Branch prediction: 4096 2-bit counters indexed by PC xor six bits of
  branch history, a 4096-entry branch target buffer (block RAM) with one bit
  of hysteresis, and an 8-entry return-address stack. EX checks every
  prediction, so predictor contents never affect results

The pipeline reaches memory through two request/response buses (`ibus`,
`dbus`): a request is accepted when `gnt` is high and answered one or more
cycles later with `rvalid`. That is how block RAM behaves (answer the next
cycle), and a cache or slower bus only has to delay `gnt` or `rvalid`. The
page-table walker uses the same protocol. The reference core keeps its simple
same-cycle memory; because the two cores are compared per executed step, bus
timing does not affect the comparison.

`rtl/cache.sv` is a cache with 32-byte lines for that bus, direct-mapped or
set-associative (`SETS`, `WAYS`). The simulation SoC and the synthesis top put a
64 KiB 4-way instruction cache and a 32 KiB direct-mapped data cache between
the pipeline and memory (`CACHES=0` removes them). Read hits run at one per
cycle; a miss fetches the whole line; writes are write-through with no
allocation, so memory is always current. `icbi` and HID0[ICFI] invalidate the
whole instruction cache, and `icbi`/`isync` refetch what follows. I/O addresses
(0xFxxxxxxx) and accesses that straddle a word boundary bypass the cache. As on
real hardware, code that is rewritten without `icbi` may run stale.

Verification, all passing:

| Check | What it compares |
|---|---|
| `make test` | both cores vs QEMU (`qemu-ppc -cpu 750`) on the C/asm test programs, then pipeline vs reference in lockstep |
| `make test` (supervisor part) | bare-metal exception tests on both cores vs full-system QEMU (`qemu-system-ppc -M 40p -cpu 750`), plus lockstep |
| `make fprandtest` | random and boundary-directed floating-point programs: pipeline vs QEMU after every instruction, plus lockstep |
| `make test` (last part) | every test again in lockstep with pseudo-random wait states on both buses of the pipeline (requests refused, responses delayed up to 3 cycles) |
| `make linux-jitter` | the whole Linux boot in lockstep under the same random wait states |
| `make randtest` | random instruction programs (now including string ops, `dcbz`, `lwarx`/`stwcx.`): pipeline vs QEMU output, plus lockstep vs reference. 230 seeds x 2,000 instructions pass |

Supervisor tests (`sw/sys/`): `exc` (every exception type, user mode), `irq`
(decrementer interrupts at pseudo-random points under load), `mmu` (BATs, page
table, R/C bits, protection, faults, tlbie, segment switch), `vm` (all code and
data through the page table via two aliased mappings that keep evicting each
other from the TLBs, with interrupts), `insn` (atomics, `dcbz`, string ops,
page-crossing loads and stores including a missing second page), `fp` (FP
register moves, load/store forms, FPSCR), `cache` (rewritten code with `icbi`
and HID0[ICFI], data larger than the cache with conflicting lines, stores of
every size and alignment). `sw/tests/fp.c` is compiled C
floating-point code (series, Newton iterations, conversions).

The lockstep checker compares every retired step (PC, instruction, register
writes, CR/XER/LR/CTR, store address/data) and prints the first divergence with
context. Planted bugs (wrong forwarding priority, wrong rotate mask) were caught
within a few seeds.

Pipeline CPI with the caches in front of a memory that answers in one cycle:

| Test | CPI |
|---|---|
| arith | 1.14 |
| isa | 1.21 |
| sort | 0.85 |
| Linux boot (7.0) | 1.09 |

History of the Linux 7.0 boot figure: 2.16 after the timing work described
under "Synthesis results" (multiplier two extra cycles, FP operations four
more), 2.03 after reading later steps' registers early and not refetching on
an EE-only `mtmsr`, 1.74 with branch prediction, 1.43 with the 64 KiB 4-way
instruction cache, 1.36 with the history-indexed predictor, larger target
buffer and return stack, 1.35 with next-line prefetch, 1.22 executing a simple
instruction alongside the one before it, 1.15 with the swapped order as
well (a simple instruction alongside the one after it), 1.11 with load
values read early from the data cache (below), and 1.09 with the data cache
doubled to 64 KiB. The three small tests were rebuilt with GCC 15 along the
way, so their figures are not comparable with older ones (1.38, 1.69, 1.42
before any of this, with GCC 13 binaries).

`+pipestats` on either simulator prints where the cycles went, each cycle
charged to one cause. On the Linux boot: 70% complete one or two
instructions (24% of instructions share a cycle), 4% are load-use
stalls (which also counts waiting for a data cache miss), 8% extra steps of multi-step instructions, 4% wait on
instruction cache misses, 4% follow a fetch redirect from ID, 4%
refill after a context-synchronising instruction (nearly all in the idle
loop) and 3% after a mispredicted branch (6% of conditional
branches mispredict). It also prints why instructions left ID alone, and
how many loads got their value early.

**Early load values.** A load's data arrives from the data bus while the
load is in MEM, too late in the cycle to forward, so an instruction using it
used to wait a cycle. Now the address the load in ID is going to have is
worked out there (from the register file and from results already in MEM)
and a second, read-only copy of the data cache is read at it on the side.
With the load in EX, if that was its address, the set read holds its line,
and no store just ahead of it or still in the cache touches that line, the
word is the load's value: it goes down the pipeline as an ordinary result
and can be forwarded. The load still makes its bus request and takes its
architectural result from the response, so nothing about when EX completes
depends on this, and the simulator stops if the two values ever differ. On
the Linux boot 82% of loads get their value this way; most of the rest have
a base register computed by the instruction just ahead. The cache set is
picked by physical address, which is not known in ID: in supervisor mode
the effective address is used (right in real mode and under BATs), in user
mode with translation on the page number in the data TLB entry the address
selects. A wrong guess only means no early value. The store just ahead is
compared by physical line, since two addresses can map to one word.
`+brtrace=file` writes one line per retired branch, for sizing predictors
offline.

### Two instructions per cycle

The pipeline has one full execution unit (`ppc_exec`) and a second lane for
simple integer instructions (`rtl/ppc_alu2.sv`: add/subtract with immediates
or carries, logical, rotates and shifts, compares, sign extension). The first
two instructions in the fetch queue execute in the same cycle when one of
them is simple and the younger does not depend on the older
(`rtl/ppc_pair.sv`), in either order:

- any instruction, then a simple one: the simple one executes in the cycle
  the first completes, and is dropped if the first is redirected;
- a simple one, then any instruction: the simple one is committed with the
  second's first step, and the second sees the condition register as the
  simple one leaves it, so a compare and the branch that tests it go together.

Loads, stores and branches always use the full unit, so at most one of those
per cycle. Instructions that change interrupt or translation state, multi-step
instructions and FP never share a cycle. If the decrementer expires between
the two, they are separated (the younger one moves to the first lane, or both
are refetched), so the interrupt is taken at exactly the same step as in the
reference core. The retire trace has a second port; the lockstep checker
compares both steps of every pair.

Instruction cache shapes tried on the Linux boot (misses, CPI): 32 KiB
direct-mapped 616k, 1.74; 32 KiB 2-way 408k, 1.61; 32 KiB 4-way 315k, 1.56;
64 KiB 2-way 199k, 1.49; 64 KiB 4-way 105k, 1.43. Next-line prefetch (fetch
line L+1 in the background after a miss on L, and on first use of a
prefetched line) brings the 64 KiB 4-way cache to 57k misses.

These are optimistic: a real memory (DDR3) will make every cache miss far more
expensive. On the Linux boot about 0.5% of fetches and 2.4% of data reads
miss. The caches exist for the slow memory to come. `arith` is divide-heavy and pays for the iterative divider.

Implemented ISA: integer arithmetic (all carrying, extended, overflow and record
forms), multiply/divide, logical, shifts, rotates, `cntlzw`, `extsb`/`extsh`,
compares, all CR ops, `mcrf`, `mfcr`/`mtcrf`, `mcrxr`, all branch forms,
byte/half/word loads and stores (algebraic, update, indexed, byte-reversed),
`lmw`/`stmw`, `mfspr`/`mtspr` (XER, LR, CTR, SRR0/1, SPRG0-3, DEC, TB, PVR, HID0/1),
`mfmsr`/`mtmsr`, `mftb`, `lwarx`/`stwcx.`, `dcbz` (32-byte blocks), string ops
(`lswi`/`lswx`/`stswi`/`stswx`), and storage-only versions of the 750's cache,
thermal, breakpoint and performance-monitor registers.

Multi-step instructions (`lmw`/`stmw`, `dcbz`, string ops) run on a small
sequencer in the execute unit, one memory access per step. The same sequencer
splits an ordinary unaligned load or store that straddles a page boundary into
byte steps, so each page is translated and can fault on its own.

Exception model (both cores, precise):
- MSR (EE, PR, FP, ME, FE0/1, SE, BE, IP, IR, DR, RI stored; EE, PR, FP, IP acted on), SRR0/SRR1, `rfi`, `sc`, `tw`/`twi`
- program exception for illegal, privileged (user mode) and trap, with the SRR1 reason bits
- FP unavailable (0x800) for FP instructions while MSR[FP]=0
- decrementer interrupt (latched when DEC passes zero, taken when EE=1) and an external interrupt input
- vectors at 0x000nnn00, or 0xFFFnnn00 with MSR[IP]=1

In simulation the time base and decrementer count executed steps, not clock
cycles, so both cores see the same timer values and interrupts land on the same
instruction; that is what lets the interrupt stress test run in lockstep. On an
FPGA they will count a real clock.

Known differences from QEMU 8.2's 750 model (tests avoid them):
- QEMU does not let `mtmsr` change MSR[ME]; g3core does (as real hardware).
- QEMU clears MSR[IP] on exception entry; g3core preserves it (as real hardware).

MMU (`rtl/ppc_mmu.sv`, shared by both cores):
- 4 instruction + 4 data BATs, 16 segment registers (`mtsr`/`mfsr`/`mtsrin`/`mfsrin`), SDR1
- hardware walk of the hashed page table (primary and secondary groups), with
  Referenced/Changed bit updates written back to the page table
- separate 64-entry direct-mapped instruction and data TLBs tagged by VSID, `tlbie`
- protection keys (Ks/Kp with PP), no-execute segments
- ISI (0x400) and DSI (0x300) with SRR1 / DSISR / DAR set as on the 750
- in the pipeline, fetches that miss the TLB or fault travel as markers and are
  resolved non-speculatively in EX; data addresses translate in EX; instructions
  that change the translation context flush younger fetches

MMU limitations: a misaligned `lmw`/`stmw` word that crosses a page boundary is
translated by its first byte only; direct-store segments fault; a faulting
multi-step instruction or page-crossing store may have completed part of its
work (allowed by the architecture; QEMU completes none). `stwcx.` succeeds only
at the address of the preceding `lwarx` (a real 750 checks just the reservation
flag); exceptions do not clear the reservation.
QEMU also lets code execute from a page with no read access (key=1, PP=00);
g3core raises ISI as real hardware does.

Floating point (`rtl/ppc_fpu.sv`, IEEE 754 with PowerPC semantics):
- `fadd`/`fsub`/`fmul`/`fdiv` and the fused `fmadd`/`fmsub`/`fnmadd`/`fnmsub`,
  each in double and single precision, exact with a single rounding
- `frsp`, `fctiw`/`fctiwz`, `fcmpu`/`fcmpo`, `fsel`, `fmr`/`fneg`/`fabs`/`fnabs`
- `lfs`/`stfs`/`lfd`/`stfd` in all addressing forms, `stfiwx`
- FPSCR: all four rounding modes, the sticky exception bits (overflow,
  underflow, zero-divide, inexact and the invalid-operation causes), FX/FEX/VX,
  FI, the result class (FPRF), `mffs`/`mtfsf`/`mtfsfi`/`mtfsb0`/`mtfsb1`/`mcrfs`,
  and the record (`.`) forms that copy FPSCR bits to CR1
- the 32 FPRs live in the same register file as the GPRs as 32-bit halves; an
  FP instruction takes 2 or 3 sequencer steps (operands, compute, second word)
- integer `divw`/`divwu` use a separate iterative divider (`rtl/ppc_div.sv`,
  17 cycles) and the integer multiplies a registered multiplier
  (`rtl/ppc_mul.sv`, 2 cycles); the execute unit raises `busy` while a unit is
  working

Checked with `make fprandtest`: random FP programs plus operands constructed to
land on rounding ties, denormal and overflow boundaries, in all rounding modes,
compared with QEMU after every instruction (result bits, FPSCR, CR). Over
80,000 FP operations pass.

FP limitations and known differences from QEMU 8.2:
- `fres`, `frsqrte`, `fsqrt` are not implemented (program exception); the 750
  has no `fsqrt`, and the two estimate instructions are rarely used.
- Enabled FP exceptions do not trap (FE0/FE1 are stored but ignored) and the
  result is always the "exception disabled" one.
- FPSCR[FR] is implemented but unverified: QEMU does not model it, so the tests
  mask it.
- `fnmadd`/`fnmsub` round and then negate, as the architecture specifies. QEMU
  negates before rounding, which differs in the two directed rounding modes.
- FX is set only when an exception bit goes from 0 to 1 (QEMU sets it on every
  exception); compares leave FI and the class bit C alone (QEMU rewrites them).
- The upper word of an `fctiw` result and FPRF after an invalid conversion are
  undefined by the architecture; g3core gives the same values as QEMU.
- The FPU is multi-cycle: a 53x17 multiplier used four times, a divider
  producing two quotient bits per cycle, and registered stages for operand
  unpacking, special cases, alignment, the 224-bit add, normalisation,
  denormalisation and rounding (roughly 9 cycles for an add, 13 for a
  multiply, 39 for a divide). The slowest stage is about 20 ns on an Artix-7.

MMU (`rtl/ppc_mmu.sv`, shared by both cores):
- 4 instruction + 4 data BATs, 16 segment registers (`mtsr`/`mfsr`/`mtsrin`/`mfsrin`), SDR1
- hardware walk of the hashed page table (primary and secondary groups), with
  Referenced/Changed bit updates written back to the page table
- separate 64-entry direct-mapped instruction and data TLBs tagged by VSID, `tlbie`
- protection keys (Ks/Kp with PP), no-execute segments
- ISI (0x400) and DSI (0x300) with SRR1 / DSISR / DAR set as on the 750
- in the pipeline, fetches that miss the TLB or fault travel as markers and are
  resolved non-speculatively in EX; data addresses translate in EX; instructions
  that change the translation context flush younger fetches

MMU limitations: a misaligned `lmw`/`stmw` word that crosses a page boundary is
translated by its first byte only; direct-store segments fault; a faulting
multi-step instruction or page-crossing store may have completed part of its
work (allowed by the architecture; QEMU completes none). `stwcx.` succeeds only
at the address of the preceding `lwarx` (a real 750 checks just the reservation
flag); exceptions do not clear the reservation.
QEMU also lets code execute from a page with no read access (key=1, PP=00);
g3core raises ISI as real hardware does.

Floating point so far (the part an OS needs to manage FP state): the 32 FPRs,
FPSCR, `lfd`/`stfd` in all addressing forms, `stfiwx`, `fmr`/`fneg`/`fabs`/
`fnabs`, `mffs`/`mtfsf`/`mtfsfi`/`mtfsb0`/`mtfsb1`. FP arithmetic, compares,
conversions and single-precision load/store raise a program exception, so user
programs that use floating point do not work yet. The FPRs live in the same
register file as the GPRs as 32-bit halves.

Not yet implemented: machine check, trace/single-step, alignment exception.

## Layout

```
rtl/ppc_pkg.sv      shared helpers
rtl/ppc_exec.sv     decode + execute (combinational, shared by both cores)
rtl/ppc_fpu.sv      floating-point unit (multi-cycle)
rtl/ppc_div.sv      iterative integer divider
rtl/ppc_mul.sv      two-cycle integer multiplier
rtl/ppc_ridx.sv     which registers a step reads (shared by ppc_exec and the pipeline's early read)
rtl/ppc_alu2.sv     the pipeline's second execution lane: simple integer instructions
rtl/ppc_pair.sv     which two queued instructions may execute in the same cycle
rtl/ppc_mmu.sv      BATs, segments, TLBs, page table walker
rtl/ppc_core.sv     single-cycle reference core
rtl/ppc_pipe.sv     5-stage pipeline
rtl/cache.sv        write-through cache for the request/response bus (direct-mapped or N-way; next-line prefetch and two-word reads for the instruction side)
rtl/soc_top.sv      simulation SoC: 1 MiB RAM, UART + exit MMIO at 0xF0000000; CORE=0/1 picks the core
rtl/lockstep_top.sv both SoCs side by side for trace comparison
sim/tb.cpp          Verilator driver (prints cycles, CPI, stalls, flushes)
sim/tb_lockstep.cpp lockstep trace checker
sim/tb_cache.cpp    stand-alone random test of the cache (`make cachetest`)
sw/rand/rand.c      driver for generated random tests
tools/gen_random.py random instruction-sequence generator
tools/gen_fprand.py random and boundary-directed floating-point test generator
sw/common/          crt0 + exception vectors, handler framework (exc.h), linker script, tiny printf, backends
sw/sys/             supervisor-mode tests (exceptions, user mode, interrupts)
sw/tests/           test programs (C, plus optional same-named .S)
tools/difftest.sh   runs each test on a sim and under qemu-ppc, diffs output
tools/lockstep.sh   runs each test in lockstep
tools/randtest.sh   generate, build and check random tests
tools/systest.sh    supervisor tests: both cores vs QEMU system, plus lockstep
tools/qemu_sys.py   runs a bare-metal ELF on QEMU's 750 (machine 40p), captures the UART
linux/              Linux bring-up: platform file, device trees, boot stub, init, build script
tools/linuxtest.sh  boots Linux on QEMU and both simulators and compares
tools/linux_qemu.py runs the Linux image on QEMU's 750
```

## Usage

`tools/setup.sh` installs everything on Ubuntu 24.04, builds, and runs the
whole suite (`--linux` adds the kernel build and boot). `CLAUDE.md` has working
notes for continuing the project in Claude Code.

Requires `verilator` (5.x), `gcc-powerpc-linux-gnu`, `qemu-user`, `qemu-system-ppc`.
On Ubuntu: `sudo apt install verilator gcc-powerpc-linux-gnu qemu-user qemu-system-ppc`.
On macOS: `brew install verilator qemu`; the cross-compiler is easiest via a Linux VM or container.

```
make test          # build everything; QEMU diff for both cores + lockstep
make randtest      # 50 random programs (SEED=, N=, LEN= to change)
make run T=hello   # run one program on the pipeline simulator
```

### Linux

```
sudo apt install linux-source flex bison bc device-tree-compiler libssl-dev libelf-dev
tar xf /usr/src/linux-source-6.8.0.tar.bz2 -C ..
linux/build.sh ../linux-source-6.8.0 ../linux-build/out   # ~10 minutes on 2 cores
make linux-test LINUX_OUT=../linux-build/out
```

`linux/build.sh` copies `linux/g3core.c` into the kernel tree as a new
embedded6xx platform, configures from `tinyconfig` plus `linux/g3core.config`,
builds `vmlinux` with `linux/init.c` as the only user-space program, and
assembles a flat RAM image (kernel at 0, device tree at 0x01E00000, boot stub
at 0x01F00000). The simulated SoC for Linux has 32 MiB of RAM and a
transmit-only 16550 UART at 0xF0001000 used in polling mode; there is no
interrupt controller, only the decrementer. In simulation the time base counts
instructions, and the device tree declares 2 MHz, so "kernel time" is not wall
time.

Note: Verilator needs `-fno-case` (set in the Makefile); without it, 5.020
expands the nested decode `case` statements into ~44 MB of C++ and runs out of memory.

Every test is built twice from the same source: once for the bare-metal SoC
and once as a static Linux binary that runs under QEMU (the golden model). A
test passes when both produce identical output and exit codes.

## Roadmap

| Phase | Goal |
|---|---|
| **0** (done) | Single-cycle integer reference core, differential tests vs QEMU |
| **1** (done) | In-order pipeline, forwarding, load-use interlock, branch prediction, lockstep + random testing |
| **2a** (done) | Exceptions: MSR, `sc`/`rfi`, program/trap/privilege, FP unavailable, decrementer + external interrupt, user mode |
| **2b** (done) | BATs, segments, hardware page table walk, TLBs, DSI/ISI, atomics, `dcbz`, string ops, page-crossing accesses, FP state instructions; Linux 6.8 boots to user space |
| 3 | FPU: IEEE double, fused multiply-add, FPSCR; pass IEEE test vectors |
| 4 | Caches, DDR3 (LiteDRAM), FPGA bring-up on Artix-7 |
| 5 | mac99-style platform (OpenPIC, MacIO/KeyLargo subset, framebuffer + NDRV), OpenBIOS, Mac OS 9 |

## Synthesis results

`tools/vivado.sh` runs Vivado synthesis, place and route on `rtl/g3core_top.sv`
(pipeline + both caches, out of context) and `tools/synth.sh` a quicker
Yosys-only resource estimate. On an Artix-7 100T (xc7a100tcsg324-1, Vivado
2026.2): about 27,100 LUTs (43%), 6,900 flip-flops, 57 block RAM tiles, 7
DSPs, and about 51 MHz routed (asked for 18.5 ns; the last six builds, of
slightly different logic, ranged from 50.6 to 52.6 MHz).
Results move from run to run and between placer strategies
(`PLACE_DIRECTIVE=`): two builds of nearly identical logic during this work
came out at 50.1 and 47.3 MHz, so treat a margin this small as none.

How it got there: 27,800 LUTs and 51.3 MHz before the work below; the
history predictor, block-RAM target buffer and next-line prefetch took it to
33,600 LUTs and 49.3 MHz; two-wide fetch and the second execution lane to
40,700 LUTs and 50.6 MHz; moving the instruction cache's valid bits into its
tag RAM and sending the fetch request without waiting for EX's redirect to
28,500 LUTs and 51.7 MHz; early load values to 30,100 LUTs, 8.5 more block
RAM tiles (the second copy of the data cache) and 52.6 MHz; a 64 KiB data
cache with its valid bits in the tag RAM too to 27,100 LUTs, 57 block RAM
tiles and about 51 MHz. Three things made the second lane fit in the cycle:
- a branch never uses the compare result of the instruction beside it in the
  same cycle (that version routed at 37.5 MHz); it is checked a cycle later;
- each instruction's pairing class and branch counter are worked out as it
  enters the fetch queue, so ID starts from registers;
- the queue computes both of its possible next states and the late "ID
  moves" signal only selects between them.
The instruction cache's valid bits used to be 2,048 flip-flops with wide read
and write decoding, and the cache 11,500 LUTs. They are now a valid bit and a
flush generation number stored beside each tag (a flush is one increment; when
the number wraps, every 256 flushes, and after reset, the tags are swept, one
set per cycle), and the cache is about 600 LUTs. The data cache works the same
way (with flip-flops it was 13,700 LUTs at 64 KiB, now 400); a store across a
word boundary, which makes the lines it touches not valid, takes one more
cycle in the cache to do so.

**Slow memory.** The simulated memory answers in the next cycle. `MEM_LAT=n`
(`make linux-sim LSIM_TAG=-lat12 LSIM_G=-GMEM_LAT=12`) makes a read take n
cycles unless it continues a line fill, and leaves writes alone: a controller
that reads a line at a time and queues writes. With n = 12 the Linux boot
goes from 1.09 to 1.21 cycles per instruction, and waiting for instruction
cache misses from 5% to 11% of cycles (about 36 cycles a miss). Measured that
way: a 32 KiB data cache with 2 or 4 ways has a third fewer misses than a
direct-mapped one but loses the early load read, and is slower overall than
64 KiB direct-mapped, which has the same misses; next-line instruction
prefetch, a small gain with fast memory, is a small loss (1.210 with, 1.203
without), because a miss often has to wait for a prefetch already under way.

The worst path used to run from EX's branch check through "fetch is
redirected" into the instruction cache's request. The request now goes out
regardless; if EX redirects fetch in that cycle the request is for the wrong
address and its response is dropped, and the fetch from the right address
goes out as that response arrives, so a cache hit costs nothing (Linux boot
CPI unchanged at 1.147). What limits the clock now is a load: forwarded base
register, address adder, data TLB lookup, "does EX complete", then the fetch
queue's choice between its two next states.

The first run was 37,340 LUTs, 18,175 flip-flops and 26.9 MHz. What changed:
- the register file and TLB entries map onto LUT RAM (the register file as two
  single-write banks plus a flag per GPR saying which bank is current);
- cache valid bits are looked up for the registered request, and the cache
  array address no longer depends on whether the request is accepted;
- the integer multiplier and the FPU work from registered operands, and the
  FPU's alignment and rounding stages are split;
- the register file is read the cycle before a step executes (in ID for a new
  instruction; during the previous step for later steps of a multi-step one);
- the effective address leaves `ppc_exec` from a single three-input adder
  (base + displacement + per-step offset) instead of two adders in series,
  and the page-straddle check has its own 12-bit adder. Verilator compares
  the one-adder address with the case-by-case one on every memory access;
- the instruction cache flush is registered (it arrives a cycle later, still
  before the refetch that follows `icbi` or HID0[ICFI] is looked up);
- forwarding: whether a read index matches the register MEM or WB is writing
  is worked out the cycle before and registered, and checked in simulation
  against the direct comparison;
- the caches read their arrays whenever a request could be accepted, so the
  block RAM enables do not depend on the core's request, and the MMU's
  register write enables combine the (late) write strobe last.

What limits it now: the chain through EX to the instruction cache's control
state again (19.8 ns: effective address, data TLB and BAT lookup, the
decision to complete the step or redirect, the fetch request), with the path
from EX into the fetch queue just behind. Going meaningfully past 50 MHz
means registering EX's redirect before it reaches fetch (one more cycle per
mispredicted branch) and giving data translation its own stage.

## Next steps

1. Rest of phase 4: data translation out of the EX cycle, a real-time time base,
   separate GPR and FPR register files, a wider data cache, per-line `icbi`,
   2-way TLBs; then synthesis and FPGA bring-up on an Artix-7 board with DDR3.
2. Performance with real memory: a prefetch policy that only follows a run
   it has seen (or can be overtaken by a miss), and line fills as one burst.
   A store buffer has nothing to recover while the memory controller queues
   writes.
   Performance otherwise (see `+pipestats`): 8% of cycles on the Linux boot are the
   extra steps of `stmw` (667k) and `dcbz` (836k). Each is one store per
   cycle, the same as separate store instructions, so nothing is wasted
   there; doing better needs two stores per cycle (a 64-bit data path), which
   would also let two loads or stores pair. Load-use stalls (5%) are mostly
   loads whose base register comes from the instruction just ahead, and data
   cache misses. About half
   the instructions that leave ID alone do so because the next one is not
   pairable (two loads or stores, or a dependency), and a quarter because
   fetch has not delivered a second one. A store buffer once memory is slow.
   Timing: the load address / data TLB / "EX completes" path and the check
   of the early load value are the limits.
3. A fuller Linux user space as a harder test: BusyBox or a small glibc/musl
   program set, UART receive for an interactive console, an external interrupt
   controller.
4. Remaining FP items: `fres`/`frsqrte`, enabled-exception traps, an FR check
   against IEEE test vectors or real hardware.
5. Mac OS 9 platform (phase 5).
