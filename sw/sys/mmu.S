# Single-instruction memory accesses with labels, so page-fault handlers can
# report and skip the exact instruction.
    .text
    .globl peek, peek_insn, poke, poke_insn, peekb, peekb_insn
peek:                            # unsigned peek(unsigned *a)
peek_insn:
    lwz     r3, 0(r3)
    blr
poke:                            # void poke(unsigned *a, unsigned v)
poke_insn:
    stw     r4, 0(r3)
    blr
peekb:
peekb_insn:
    lbz     r3, 0(r3)
    blr

    .globl stmw_cross, stmw_insn
stmw_cross:                      # stmw of r29..r31 starting at address r3
    stwu    r1, -32(r1)
    stmw    r29, 16(r1)
    li      r29, 0x111
    li      r30, 0x222
    li      r31, 0x333
stmw_insn:
    stmw    r29, 0(r3)
    lmw     r29, 16(r1)
    addi    r1, r1, 32
    blr

# run_user(fn, arg): call fn(arg) in user mode; returns fn's result.
    .globl run_user, user_sc_ret
run_user:
    mflr    r0
    stw     r0, 4(r1)
    stwu    r1, -16(r1)
    mtsrr0  r3
    mfmsr   r5
    ori     r5, r5, 0x4000
    mtsrr1  r5
    lis     r5, user_back@ha
    addi    r5, r5, user_back@l
    mtlr    r5
    mr      r3, r4
    rfi
user_back:
    li      r0, 0x55
    sc
user_sc_ret:
    addi    r1, r1, 16
    lwz     r0, 4(r1)
    mtlr    r0
    blr

    .section .note.GNU-stack,"",@progbits

    .text
# alias_sl(st, ld, v): store v at st, load from ld in the next instruction
# and use the value at once. st and ld may be two addresses of one word.
    .globl alias_sl
alias_sl:
    nop
    nop
    stw     r5, 0(r3)
    lwz     r6, 0(r4)
    addi    r3, r6, 1
    blr

# A compare directly followed by a load that faults. The pipeline can execute
# the two in one cycle; the compare's result must survive the fault. Two
# copies, at both alignments within a fetch pair. The DSI handler skips the
# load. unsigned cmp_fault(unsigned *a, unsigned x)
    .globl cmp_fault, cmp_fault_insn, cmp_fault2, cmp_fault2_insn
    .balign 8
cmp_fault:
    li    0, 0
    mtcrf 0xFF, 0
    addi  4, 4, 0                # (depends on nothing ahead, feeds the compare: the compare cannot pair backwards)
    cmpwi 5, 4, 7
cmp_fault_insn:
    lwz   5, 0(3)
    mfcr  3
    blr
    .balign 8
    nop
cmp_fault2:
    li    0, 0
    mtcrf 0xFF, 0
    addi  4, 4, 0
    cmplwi 2, 4, 9
cmp_fault2_insn:
    stw   5, 0(3)
    mfcr  3
    blr

