# g3core: working notes for Claude Code

An open 32-bit PowerPC 750-class ("G3") CPU core in SystemVerilog. Long-term
goal: boot classic Mac OS 9 on an FPGA (Artix-7 class), as part of a compact
retro-Mac box with real legacy ports. Current state and roadmap are in
`README.md` (keep its Status and Next steps sections up to date when you finish
a piece of work).

## First thing on a new machine

```
tools/setup.sh            # installs tools, builds, runs the whole test suite
tools/setup.sh --linux    # also builds the Linux image and boots it
```

Developed on Ubuntu 24.04 (Verilator 5.020, GCC 13 cross-compiler, QEMU 8.2).

On macOS (or any non-Ubuntu host with Docker, e.g. OrbStack), run everything
in the same toolchain inside a container: `tools/dev.sh make test`, or
`tools/dev.sh` for a shell. The image (`tools/docker/Dockerfile`) is built on
first use; it runs natively on Apple Silicon. The full suite passes there.

## Everyday commands

```
make test                     # everything below except Linux and random tests (~5 min)
make cachetest                # the cache alone: random reads against a memory model (part of make test)
make randtest N=20            # random integer programs vs QEMU
make fprandtest N=10          # random + boundary floating-point programs vs QEMU
make linux-test LINUX_OUT=../linux-build/out     # boot Linux on QEMU, pipeline, and lockstep
make linux-jitter LINUX_OUT=../linux-build/out   # Linux boot in lockstep with random bus wait states
make run T=hello              # one program on the pipeline simulator
build/ls/Vlockstep_top +img=build/sys/mmu.hex    # one test in lockstep; prints the first divergence
build/sim1/Vsoc_top +img=build/sw/sort.hex +pipestats   # where the pipeline's cycles went, by cause
build/linux/Vsoc_top +bin=../linux-build/out/linux-sim.bin +max_cycles=2000000000 +pipestats +cachestats  # same for the Linux boot
make linux-sim LSIM_TAG=-lat12 LSIM_G=-GMEM_LAT=12   # variant build in build/linux-lat12/: memory reads take 12 cycles
```

## How the design is organised

- `rtl/ppc_exec.sv` holds all instruction semantics and is shared by both
  cores. `rtl/ppc_core.sv` is the simple reference core; `rtl/ppc_pipe.sv` is
  the real pipeline. `rtl/ppc_mmu.sv` and `rtl/ppc_fpu.sv` are shared too.
- The two cores are compared per *architectural step* (one instruction, or
  one step of a multi-step instruction), never per clock cycle. The time base
  and decrementer count steps in simulation for the same reason. Anything you
  add must keep "what happens in step N" identical in both cores; cycle timing
  is free to differ.
- Multi-step instructions (lmw/stmw, dcbz, string ops, page-crossing accesses,
  FP ops) run on the sequencer in `ppc_exec` (`ms_active`/`ms_reg`).
- The register file has 128 32-bit entries: 0-31 GPRs, 32 a hidden temporary,
  64-127 the FPRs as halves.
- All exceptions are recognised in EX, and all architectural state except the
  register file commits there. A store commits when its bus request is granted.
- The pipeline's memory buses are request/grant with a later `rvalid`; one
  request outstanding per bus, and a slave grants a new request only once the
  previous response has been delivered. `rtl/cache.sv` relies on that.
- `ppc_exec` contains three multi-cycle units (FPU, integer divider, integer multiplier) and raises
  `busy`; a core must not complete the step while it is high.
- The pipeline reads the register file one cycle before a step executes
  (`e_*_idx`, `pre_*`, `e_rdy` in `ppc_pipe.sv`; indices from `ppc_ridx.sv`).
  A step's read indices must stay a function of the instruction and the
  sequencer state only. The next step of a multi-step instruction is
  read early on the assumption that the sequencer counter goes up by one
  (`ms_reg_p`); any other next counter still works but costs a cycle.
- `mtmsr` refetches what follows only if it changes MSR bits other than EE
  and RI.
- Branch prediction (history-indexed counters, target buffer in block RAM
  read a cycle ahead, return stack) lives in `ppc_pipe.sv` and is only a
  hint: EX checks every prediction, and ID redirects fetch when the target
  buffer disagrees with it. Predictor contents never affect results.
- Fetch is two-wide: F1 asks for an 8-byte pair, F2 puts one or two
  instructions into a four-entry queue (`fq`), and ID is the head of the
  queue. The cache's second word is optional (`ibus_rvalid2`); `BUS_JITTER`
  builds withhold it at random to exercise that.
- Two instructions can execute per cycle: `ppc_exec` runs one and
  `ppc_alu2` (simple integer instructions only) the other. `ppc_pair.sv`
  decides, from the two instructions alone, whether the first two in the
  queue may share a cycle and in which order ("pair": older in `ppc_exec`;
  "swap": older in `ppc_alu2`). It must be conservative: a wrong yes is a
  wrong result. Anything dynamic is handled in `ppc_pipe.sv`: the second
  lane's instruction is dropped if the first is redirected; if the
  decrementer expires between the two they are separated (`demote`,
  `swap_blk`/`solo`); in swapped order an interrupt is taken at the older
  instruction's address (`sw_int`).
- In swapped order a `bc` beside the compare it tests is not resolved in EX:
  it goes ahead as predicted and is checked the next cycle from registers
  (`lb_*`, `late_mis`), which stops whatever is in EX then. Do not feed
  `ppc_alu2` results into `ppc_exec` in the same cycle; that path was tried
  and cost 12 MHz.
- A new instruction in `ppc_alu2` must compute exactly what `ppc_exec` does
  for it (lockstep checks every step), and `ppc_pair`'s tables must know
  what any instruction allowed to pair reads and writes.
- The retire trace has a second port (`tr2_*`, with `tr2_first` saying which
  of the two steps is older); the lockstep testbench merges them. The
  register file has a third bank (`gpr2`) for the second lane's result.
- `cache.sv` with PREFETCH=1 fetches the next line in the background and is
  read-only (no writes). Every cache's valid bits are in the tag RAM as
  {valid, flush generation}: a line is valid if its generation equals
  `cur_gen`, a flush increments `cur_gen`, and a wrap or reset sweeps the
  tags (`sw_*`) while the cache accepts nothing. They are read with the
  tags, so they are as of the request's acceptance, not live: anything that
  clears a valid bit must finish before the next request is accepted (a
  store across a word boundary holds the cache in INV2 for that). `make cachetest` uses GENW=3 so wraps are frequent, and its
  memory changes at every flush so a line that survives one shows.
- Early load values: `pk_addr` (ID) reads a second copy of the data cache
  (`cache.sv`, PEEK=1, direct-mapped only) every cycle, at a guessed
  physical address (`g_page`, `g_rpn` from the data TLB in user mode); in EX, `fast_ok`
  says the word read last cycle is the load's value, and it then travels as
  `m.rf_val` with `m.fast` set so it can be forwarded from MEM. The load
  still makes its bus request and WB takes the bus's value; Verilator stops
  with "early load value ... differs" if they disagree. `fast_ok` must stay
  out of `ex_go` and anything else that decides whether EX completes. If
  you add a way for memory or the data cache to change (a new store path, a
  cache flush, a second way), `pk_busy` in the cache and `f_store` in the
  pipeline are what keep the early read from being stale.
- The fetch request (`ibus_req`) does not depend on `redirect`. A request
  sent in a cycle EX redirects fetch is tracked in F2 as a killed fetch; F1
  may send again in the cycle a killed fetch's response arrives (`f2_dead`).
  Keep `redirect` out of anything that reaches the instruction bus.
- Forwarding in EX uses registered match bits (`fe_*`) computed the cycle
  before from the values MEM, WB and the read indices are about to take. If
  you change when `m`, `w` or `e_*_idx` are loaded, change `fe_next` with it;
  Verilator stops with "registered forwarding match is wrong" otherwise.
- The test binaries in build/ depend on the compiler: GCC 13 (the container)
  and GCC 15 (Ubuntu 26.04) give different instruction counts and CPI.
- The effective address that leaves `ppc_exec` comes from the one-adder
  block (`ea_fast`), not from the `ea = ...` lines in the main decode block.
  A new addressing case must be added in both; Verilator stops with "one-adder
  EA ... differs" if they disagree.
- Storage that should be RAM (register file, TLB entries, cache arrays) is
  written from its own clocked block with no reset; keep it that way or
  Vivado turns it back into flip-flops.

## How changes are verified (please keep doing this)

1. QEMU is the reference: `qemu-ppc -cpu 750` for user-level tests
   (`sw/tests`, random tests) and `qemu-system-ppc -M 40p -cpu 750` for
   supervisor tests (`sw/sys`) and Linux.
2. The reference core is checked against QEMU; the pipeline is checked against
   QEMU and against the reference core in lockstep, with and without random
   bus wait states.
3. After adding a feature, plant two or three realistic bugs and confirm the
   tests fail. Several times the first version of a test missed a planted bug
   and had to be strengthened. Report honestly which ones were caught.
4. Where QEMU and the architecture disagree, follow the architecture and make
   the test avoid or mask the difference. The known cases are listed in the
   README (MSR[ME]/[IP] handling, FX and compare behaviour in the FPSCR, FR,
   negated multiply-add in directed rounding modes, partial multi-step stores).

## Pitfalls already hit

- Verilator needs `-fno-case` (in the Makefile). Without it the nested decode
  `case` statements expand into tens of MB of C++ and exhaust memory.
- Verilator reports UNOPTFLAT if a value fed back into the big decode
  `always_comb` in `ppc_exec` is selected by a signal assigned inside that same
  block. Keep selectors (`spr_idx`, `sr_idx`, `ms_ridx`, `ra_idx`, ...) as
  separate `assign`s.
- Large arrays cannot be cleared in a reset loop; the register file uses an
  `initial` block.
- In shell loops, `r="$(basename $t)=$?"` reads the exit code of `basename`,
  not of the simulator. Save `$?` into a variable first.
- QEMU's decrementer runs on host time, so anything counting interrupts under
  QEMU is nondeterministic; the tests avoid printing such counts on the QEMU side.
- QEMU does not model self-modifying translation contexts the way hardware
  does: put an `isync` after `mtsr`/`mtmsr` in tests.
- The simulators print the program's UART output on stdout and statistics on
  stderr; exit status is the program's exit code (101 bus error, 102 timeout,
  99 unhandled exception reported by the test's own handler).
- A kernel rebuild takes about 10 minutes on 2 cores; `linux/build.sh` is
  incremental after the first run.

## Not done yet (see README for detail)

Timing closure and FPGA bring-up, wider data cache, `fres`/`frsqrte`,
trapping FP exceptions, an interactive Linux console, the Mac OS 9 platform.

Synthesis: `tools/vivado.sh` (Vivado 2026.2 in /opt/Xilinx, out-of-context
place and route, about 30 min; `PART=`, `PERIOD_NS=`, `OUT=` override) and
`tools/synth.sh` (Yosys, logic only). Results and what limits timing are in
the README under "Synthesis results": 52.6 MHz on xc7a100tcsg324-1
(PERIOD_NS=18.5), and results vary by more than that between runs, so re-run
it after any change to ID, EX, the MMU, the caches or the FPU. Anything that
depends on whether EX completes this cycle (`ex_go`, `adv`, `redirect`) must
reach registers through as little logic as possible: see how the fetch queue
selects between two precomputed next states. Vivado 2026.2 segfaults in a post-route phys_opt_design on
this design; that pass is off unless POST_ROUTE_PHYSOPT=1. Set
PERIOD_NS near the expected result; a far-too-tight target makes the router
do worse.
