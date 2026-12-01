// g3core pipelined core
//
// Six stages, in order:
//
//   F1   PC, instruction TLB lookup, fetch request
//   F2   wait for the fetch response
//   ID   static branch prediction: b, unconditional bc/bclr/bcctr and
//        backward bc are predicted taken and redirect fetch from here
//   EX   register read + forwarding, ppc_exec, data TLB lookup, data request,
//        all architectural state except the register file, branch resolve
//   MEM  wait for the data response
//   WB   register file write, retire
//
// Memory is reached through two request/response buses (ibus, dbus): a
// request is accepted in a cycle where gnt is high and its response arrives
// one or more cycles later with rvalid. One request per bus may be
// outstanding. This matches block RAM (response the next cycle) and leaves
// room for caches or a slower bus, which simply delay gnt or rvalid.
//
// Design notes
// - The register file is read in EX with forwarding from MEM and WB. A load's
//   data is not available until WB, so an instruction that needs it waits in
//   EX while the load is in MEM.
// - CR/XER/LR/CTR/MSR/SPRs are committed in EX, and every exception is
//   recognised there, so exceptions are precise without undo logic. A store
//   is committed when its bus request is accepted.
// - Time base and decrementer advance once per EX step, matching ppc_core.
// - MMU: a fetch that misses the TLB or faults is not acted on speculatively;
//   it travels down the pipe as a marker and is resolved when it reaches EX
//   (page walk then refetch, or ISI). Data addresses are translated in EX.
//   The walker uses the data bus while EX is stalled and MEM is empty.
//   Instructions that change the translation context flush younger fetches.
// - A redirect while a fetch is outstanding marks that fetch as killed; its
//   response is dropped when it arrives.
// - Multi-step instructions stay in EX, one step per data request.
// - The retire trace has exactly the same meaning as ppc_core's, so the two
//   cores can be compared step by step whatever the bus timing.

module ppc_pipe #(
    parameter logic [31:0] RESET_PC = 32'h0000_0100,
    parameter logic [31:0] PVR      = 32'h0008_0301,
    parameter bit          FETCH2   = 1     // the instruction bus can return two words (ibus_rvalid2)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        irq,
    // instruction bus (physical addresses, word reads)
    output logic        ibus_req,
    input  logic        ibus_gnt,
    output logic [31:0] ibus_addr,
    input  logic        ibus_rvalid,
    input  logic [31:0] ibus_rdata,
    input  logic        ibus_rvalid2,   // with ibus_rvalid: ibus_rdata2 is the word at addr + 4
    input  logic [31:0] ibus_rdata2,
    output logic        icache_flush,   // icbi executed or HID0[ICFI] written
    // data bus (physical addresses; size 0/1/2 = byte/half/word, data right-aligned)
    output logic        dbus_req,
    input  logic        dbus_gnt,
    output logic [31:0] dbus_addr,
    output logic [1:0]  dbus_size,
    output logic        dbus_we,
    output logic [31:0] dbus_wdata,
    input  logic        dbus_rvalid,
    input  logic [31:0] dbus_rdata,
    // early look into the data cache (see cache.sv, pk_*); tie pk_ok low if there is none
    output logic [31:0] pk_addr,        //   where to read (a guess at the physical address)
    input  logic        pk_ok,
    input  logic [26:0] pk_line,
    input  logic [31:0] pk_word,
    output logic [63:0] instret,
    output logic [63:0] cycles,
    output logic        tr_valid,
    output logic [31:0] tr_pc, tr_insn,
    output logic        tr_rf_we,  output logic [6:0] tr_rf_idx, output logic [31:0] tr_rf_val,
    output logic        tr_up_we,  output logic [4:0] tr_up_idx, output logic [31:0] tr_up_val,
    output logic [31:0] tr_cr, tr_xer, tr_lr, tr_ctr, tr_msr,
    output logic        tr_exc,
    output logic        tr_st,     output logic [31:0] tr_st_addr, tr_st_data,
    output logic [1:0]  tr_st_size,
    // a second step retired in the same cycle (after the one above)
    output logic        tr2_valid,
    output logic [31:0] tr2_pc, tr2_insn,
    output logic        tr2_rf_we, output logic [4:0] tr2_rf_idx, output logic [31:0] tr2_rf_val,
    output logic [31:0] tr2_cr, tr2_xer, tr2_lr, tr2_ctr, tr2_msr,
    output logic        tr2_first,      //   this one is the older of the two
    // performance counters
    output logic [63:0] stall_ld_use,
    output logic [63:0] flush_branch
);
    // ------------------------------------------------------------------
    // Architectural state
    // ------------------------------------------------------------------
    // Register file: 0-31 GPRs, 32 hidden temporary (page-crossing loads),
    // 64-127 the FPRs as 32-bit halves (64+2n high word, 65+2n low word).
    //
    // Up to three results can be written in one cycle (a load with update
    // writes the loaded value and the new base, and the second lane writes
    // its result), but RAM has one write port. So there are three banks, each
    // with its own write port: gpr for the main result, gpr_up (GPRs only)
    // for the base update, gpr2 (GPRs only) for the second lane, and two
    // flip-flops per GPR recording which bank holds its current value.
    (* ram_style = "distributed" *) logic [31:0] gpr [128];
    (* ram_style = "distributed" *) logic [31:0] gpr_up [32];
    (* ram_style = "distributed" *) logic [31:0] gpr2 [32];
    logic [1:0] gpr_sel [32];
    initial for (int i = 0; i < 32; i++) begin gpr_up[i] = 32'd0; gpr2[i] = 32'd0; end
    function automatic logic [31:0] rf_read(input logic [6:0] idx);
        if (idx[6:5] == 2'b00 && gpr_sel[idx[4:0]][1])      rf_read = gpr2[idx[4:0]];
        else if (idx[6:5] == 2'b00 && gpr_sel[idx[4:0]][0]) rf_read = gpr_up[idx[4:0]];
        else                                                rf_read = gpr[idx];
    endfunction
    logic [31:0] fpscr, fpscr_n;
    logic [63:0] fp_a, fp_b, fpt_a, fpt_b;
    logic [31:0] fp_lo, fplo;
    logic        fpt_we, fplo_we;
    logic [6:0]  ra_idx, rb_idx, rs_idx;
    logic [1:0]  ld_s2d;
    // not cleared by reset (it will be block RAM); zeroed at time 0 for simulation
    initial for (int i = 0; i < 128; i++) gpr[i] = 32'd0;
    logic [31:0] cr, xer, lr, ctr, msr, srr0, srr1, dec_r, hid0, hid1;
    logic [31:0] sprg [4];
    logic [63:0] tb;

    // ------------------------------------------------------------------
    // Pipeline registers
    // ------------------------------------------------------------------
    logic [31:0] pc_f;

    // F2: one fetch in flight or waiting for room in the queue. A fetch of the
    // first word of an 8-byte pair asks for both words.
    logic        f2_valid;
    logic        f2_pend;                                         //   response not received yet
    logic        f2_have, f2_have2;                               //   response held in f2_insn (and f2_insn2)
    logic        f2_kill;                                         //   wrong path: drop the response
    logic        f2_imiss, f2_iflt;
    logic        f2_two;                                          //   two words expected
    logic [31:0] f2_pc, f2_insn, f2_insn2, f2_ifbits;
    logic [31:0] f2_npc_a, f2_npc_b;                              // where fetch went after each word

    // Fetched instructions wait in a four-entry queue. ID is its first entry
    // (d_*); the second (d2_*) can go to EX with it, in the second lane.
    typedef struct packed {
        logic [31:0] pc, insn, npc, ifbits;
        logic        seq;                                         // npc == pc + 4
        logic        imiss, iflt;                                 // fetch marker
        logic        bhit, bstr;                                  // target buffer entry used
        ppc_pkg::pclass_t k;                                      // what it reads and writes, for pairing
        logic [1:0]  bht;                                         // branch counter read for it
        logic [11:0] bidx;                                        //   and where from
    } fq_t;
    fq_t         fq [4];
    logic [2:0]  fq_cnt;
    // The instruction ID treats as "the" instruction (branch prediction, the
    // first lane in EX) is the first entry, or, when the first two swap
    // roles (see ppc_pair), the second.
    logic        swap_take;
    fq_t         l1;
    assign       l1 = swap_take ? fq[1] : fq[0];
    wire         d_valid  = (fq_cnt != 3'd0);
    wire [31:0]  d_pc     = l1.pc;
    wire [31:0]  d_insn   = l1.insn;
    wire [31:0]  d_npc    = l1.npc;
    wire [31:0]  d_ifbits = l1.ifbits;
    wire         d_imiss  = l1.imiss;
    wire         d_iflt   = l1.iflt;
    wire         d_bhit   = l1.bhit;
    wire         d_bstr   = l1.bstr;
    wire         d2_valid = (fq_cnt >= 3'd2);
    wire [31:0]  d2_insn  = swap_take ? fq[0].insn : fq[1].insn;   // the second lane's instruction
    wire [31:0]  d2_pc    = swap_take ? fq[0].pc   : fq[1].pc;
    logic        e_swap;                                          // the second lane holds the older instruction
    logic        e_late;                                          // swapped, and the first lane's bc is checked next cycle
    logic        e_ptk;                                           //   it was predicted taken
    logic [BHT_HIST-1:0] e_gh;                                    //   history before it
    logic        solo;                                            // no sharing until an instruction has retired
    logic        e2_valid; logic [31:0] e2_pc, e2_insn;          // second lane in EX
    logic        e_valid;  logic [31:0] e_pc, e_insn;            // ID/EX
    logic        e_imiss, e_iflt; logic [31:0] e_ifbits;
    logic        e_nf_i, e_nf_d;                                  // walker found no PTE
    logic [31:0] e_pred_pc;                                       // predicted next PC
    logic        e_bp_cond, e_bp_pred, e_bp_bias;                 // conditional bc: predicted taken, static bias
    logic        e_ms_active; logic [6:0] e_ms_reg;               // multi-step sequencer
    logic        resv;        logic [31:0] resv_addr;             // lwarx reservation

    typedef struct packed {                                       // second lane: a GPR result at most
        logic        valid;
        logic [31:0] pc, insn;
        logic        rf_we;      logic [4:0] rf_idx; logic [31:0] rf_val;
        logic [31:0] cr, xer, lr, ctr, msr;
        logic        first;                                       // older than the first lane's step
    } stage2_t;
    stage2_t m2, w2;

    typedef struct packed {
        logic        valid;
        logic [31:0] pc, insn;
        logic        rf_we, ld;  logic [6:0] rf_idx; logic [31:0] rf_val;
        logic        fast;                                        // ld: rf_val already holds the value loaded
        logic        mrg, acc;   logic [1:0] pos, fsize, s2d;
        logic        up_we;      logic [4:0] up_idx; logic [31:0] up_val;
        logic        st;         logic [31:0] ea, pa, st_data;
        logic [1:0]  size;       logic sext, brev;
        logic        retire;
        logic [31:0] cr, xer, lr, ctr, msr;   // trace snapshot after this step
        logic        exc;
    } stage_t;

    stage_t m, w;                                                 // EX/MEM, MEM/WB

    logic dec_pend;

    // ------------------------------------------------------------------
    // IF
    // ------------------------------------------------------------------
    logic [31:0] i_pa, i_fbits, d_pa, d_fbits, wk_addr, wk_wdata, xspr_rdata, sr_rdata;
    logic        i_ok, i_miss, i_flt, d_ok, d_miss, d_flt;
    logic        wk_start, wk_busy, wk_done, wk_nf, wk_req, wk_we, xspr_valid;

    // ------------------------------------------------------------------
    // ID: static branch prediction
    // ------------------------------------------------------------------
    wire [5:0]  d_opcd = d_insn[31:26];
    wire [4:0]  d_bo   = d_insn[25:21];
    wire [31:0] d_base = d_insn[1] ? 32'd0 : d_pc;
    // Branch prediction. None of it affects what the core computes: EX checks
    // every prediction against the real outcome, so wrong or stale predictor
    // contents only cost cycles.
    //
    //   ID  decides the predicted next PC of the instruction in ID (id_npc).
    //       b: taken. blr/bctr: to the current LR/CTR. Conditional branches:
    //       a table of 2-bit counters, indexed by PC xor the directions of the
    //       last few conditional branches, says whether this branch agrees
    //       with its static rule (bc: backward taken, forward not; conditional
    //       blr: not taken), so an untrained entry gives the static prediction.
    //   F1  guesses the next fetch PC from a branch target buffer, so a branch
    //       that ID will predict taken to the same place costs no bubble. Each
    //       instruction carries the PC fetched after it (d_npc); if ID's
    //       prediction differs, ID redirects fetch and corrects the buffer.
    //       Returns are marked in the buffer and take their target from a
    //       small return-address stack that ID maintains (push on bl, pop on blr).
    localparam int BHT_BITS = 12;                 // 4096 counters
    localparam int BHT_HIST = 6;                  // conditional-branch directions mixed into the index
    localparam int BTB_BITS = 12;                 // 4096 targets (block RAM), one per 8-byte pair
    localparam int BTB_TAGW = 8;
    localparam int BTB_TGTW = 20;                 // target bits [21:2]; the rest come from the PC
    localparam int BTB_W    = 4 + BTB_TAGW + BTB_TGTW;   // {valid, return, slot, tag, target, strong}
    localparam int RAS_BITS = 3;                  // 8 return addresses
    (* ram_style = "distributed" *) logic [1:0] bht [1 << BHT_BITS];
    (* ram_style = "block" *)       logic [BTB_W-1:0] btb [1 << BTB_BITS];
    initial begin
        for (int i = 0; i < (1 << BHT_BITS); i++) bht[i] = 2'b10;   // weakly "agrees with the static rule"
        for (int i = 0; i < (1 << BTB_BITS); i++) btb[i] = '0;
    end
    logic [29:0]         ras [1 << RAS_BITS];
    logic [RAS_BITS-1:0] ras_sp;
    wire  [31:0]         ras_top = {ras[ras_sp], 2'b00};
    logic [BHT_HIST-1:0] ghist;

    // The target buffer is block RAM, so it is read a cycle ahead, for the PC
    // that F1 is about to hold; btb_ra records which entry btb_q is, and the
    // entry is used only if that is the entry of the PC actually in F1.
    logic [BTB_W-1:0]    btb_m, btb_bd;           // RAM output; entry written in the cycle of the read
    logic                btb_byp;
    wire  [BTB_W-1:0]    btb_q = btb_byp ? btb_bd : btb_m;
    logic [BTB_BITS-1:0] btb_ra;
    wire        btb_cur = btb_ra == pc_f[3 +: BTB_BITS];
    // After a redirect from EX there was no time to read the block RAM for the
    // new PC, so a small copy of the most recent entries (LUT RAM, read in
    // the same cycle) stands in for that one fetch.
    localparam int BTS_BITS = 6;
    (* ram_style = "distributed" *) logic [BTB_W + BTB_BITS - BTS_BITS - 1:0] bts [1 << BTS_BITS];
    initial for (int i = 0; i < (1 << BTS_BITS); i++) bts[i] = '0;
    wire [BTB_W + BTB_BITS - BTS_BITS - 1:0] bts_q = bts[pc_f[3 +: BTS_BITS]];
    wire        bts_ok  = bts_q[BTB_W +: BTB_BITS - BTS_BITS] == pc_f[3 + BTS_BITS +: BTB_BITS - BTS_BITS];
    wire [BTB_W-1:0] btb_e = btb_cur ? btb_q : bts_q[BTB_W-1:0];
    wire        btb_hit = btb_e[BTB_W-1] && (btb_cur || bts_ok) &&
                          btb_e[BTB_TGTW + 1 +: BTB_TAGW] == pc_f[3 + BTB_BITS +: BTB_TAGW];
    // The entry names one word of the pair (slot) as a taken branch.
    wire        btb_slot = btb_e[BTB_W-3];
    wire        f_use0  = btb_hit && !btb_slot && !pc_f[2];      // the first word of an aligned fetch
    wire        f_use1  = btb_hit && btb_slot;                   // the odd word
    wire [31:0] btb_tgt = btb_e[BTB_W-2] ? ras_top : {pc_f[31:BTB_TGTW+2], btb_e[BTB_TGTW:1], 2'b00};
    wire        f_two   = FETCH2 && !pc_f[2] && !f_use0;          // fetch both words of the pair
    wire        f_bhit_a = pc_f[2] ? f_use1 : f_use0;
    wire [31:0] f_npc_a = f_bhit_a ? btb_tgt : pc_f + 32'd4;      // after the word at pc_f
    wire [31:0] f_npc_b = f_use1 ? btb_tgt : pc_f + 32'd8;        // after the word at pc_f + 4
    wire [31:0] f_npc   = f_two ? f_npc_b : f_npc_a;

    logic                f2_bhit_a, f2_bhit_b, f2_bstr;      // target buffer entry used for this fetch
    logic [BHT_BITS-1:0] e_bidx;
    // The counter is read as the instruction enters the queue (with the
    // history as it is then), so ID starts from a registered prediction.
    wire  [BHT_BITS-1:0] d_bidx = l1.bidx[BHT_BITS-1:0];
    wire  [1:0]          d_bht  = l1.bht;
    wire        d_is_lr  = (d_opcd == 6'd19) && (d_insn[10:1] == 10'd16);
    wire        d_is_ctr = (d_opcd == 6'd19) && (d_insn[10:1] == 10'd528);
    wire        d_always = d_bo[4] & d_bo[2];
    wire        d_bias  = (d_opcd == 6'd16) & d_insn[15];              // backward bc
    wire        d_cond  = d_valid && (d_opcd == 6'd16 || d_is_lr) && !d_always;
    wire        d_bcpred = d_bht[1] ? d_bias : ~d_bias;
    // Is the instruction in EX about to change LR or CTR? Then ID does not
    // know the register's new value yet: a blr takes the return stack's
    // guess, and a bctr waits in ID for one cycle (id_wait).
    wire        e_is_mtspr = (e_insn[31:26] == 6'd31) && (e_insn[10:1] == 10'd467);
    wire        e_is_br  = (e_insn[31:26] == 6'd16) || (e_insn[31:26] == 6'd18) ||
                           (e_insn[31:26] == 6'd19 && (e_insn[10:1] == 10'd16 || e_insn[10:1] == 10'd528));
    wire        e_wr_lr  = e_valid && ((e_is_br && e_insn[0]) || (e_is_mtspr && e_insn[20:11] == 10'h100));
    wire        e_wr_ctr = e_valid && ((e_is_br && e_insn[31:26] != 6'd18 && !e_insn[23]) ||
                                       (e_is_mtspr && e_insn[20:11] == 10'h120));
    wire        id_wait  = d_valid && d_is_ctr && d_bo[4] && e_wr_ctr;
    logic        id_taken;
    logic [31:0] id_target;
    always_comb begin
        id_taken = 1'b0; id_target = d_pc + 32'd4;
        case (d_opcd)
            6'd18: begin id_taken = 1'b1;                                  // b
                         id_target = d_base + {{6{d_insn[25]}}, d_insn[25:2], 2'b00}; end
            6'd16: begin id_taken = d_always | d_bcpred;                   // always, or as the counter says
                         id_target = d_base + {{16{d_insn[15]}}, d_insn[15:2], 2'b00}; end
            6'd19: if (d_is_lr) begin                                       // blr, conditional or not
                         id_taken = d_always | d_bcpred;
                         id_target = e_wr_lr ? ras_top : {lr[31:2], 2'b00}; end
                   else if (d_is_ctr && d_bo[4]) begin                      // bctr (unconditional)
                         id_taken = 1'b1; id_target = {ctr[31:2], 2'b00}; end
            default: ;
        endcase
        if (!d_valid) id_taken = 1'b0;
    end
    wire [31:0] id_npc = id_taken ? id_target : d_pc + 32'd4;
    wire        id_mis = d_valid && !id_wait && (d_npc != id_npc);     // fetch went somewhere else
    wire        id_ret  = d_is_lr && !d_insn[0];                       // a return: pops the stack
    wire        id_call = (d_opcd == 6'd18 || d_is_ctr || d_is_lr) && d_insn[0];   // bl, bctrl, blrl

    // Can the first two instructions in the queue go to EX together?
    logic q_pair, q_swap, q_late;
    ppc_pair u_pair (
        .q0_insn(fq[0].insn), .q1_insn(fq[1].insn), .k0(fq[0].k), .k1(fq[1].k),
        .pair(q_pair), .swap(q_swap), .late(q_late)
    );
    wire q_clean = d2_valid && !solo && !fq[0].imiss && !fq[0].iflt && !fq[1].imiss && !fq[1].iflt;
    // (swap_take must not depend on the prediction below: it selects what is predicted)
    assign swap_take = q_clean && q_swap && fq[0].seq;
    wire pair_take = q_clean && q_pair && fq[1].seq && !id_mis && !id_wait;
    wire two_take  = pair_take || swap_take;

    // ------------------------------------------------------------------
    // EX: operand fetch with forwarding
    // ------------------------------------------------------------------
    wire [5:0] e_opcd = e_insn[31:26];
    wire [4:0] e_rs   = e_insn[25:21];
    wire [4:0] e_ra   = e_insn[20:16];
    wire [4:0] e_rb   = e_insn[15:11];
    wire [9:0] e_xo10 = e_insn[10:1];
    wire [8:0] e_xo9  = e_insn[9:1];

    //
    // The register file is read the cycle before a step executes: the four
    // read indices of the step that will be in EX next (e_*_idx) and the values
    // read for them (pre_*) are registered, so EX starts from registers and
    // only has to forward from MEM and WB.
    //   - an instruction arriving from ID is read while it is in ID;
    //   - the next step of a multi-step instruction is read while the current
    //     step executes, for the step counter the sequencer is expected to
    //     move to (always the current one plus one). Should a step ever ask
    //     for a different counter, it is read in a cycle of its own instead
    //     (e_rdy low);
    //   - while a step waits in EX, pre_* follow the writes WB makes.
    // pre_* always equal what the register file holds for e_*_idx this cycle.
    logic [6:0]  e_ra_idx, e_rb_idx, e_rs_idx, e_ms_idx;
    logic [31:0] pre_a, pre_b, pre_s, pre_m;
    logic        e_rdy;
    logic [31:0] pk_ea;       // address the data cache was read at last cycle

    //
    // Whether a read index equals a register MEM or WB is writing is also
    // worked out the cycle before (fe_*: {MEM lane 2, MEM result, MEM base
    // update, WB lane 2, WB result, WB base update}, youngest first), from
    // the values the pipeline registers are about to take, so forwarding in
    // EX is a select on registered bits.
    logic [5:0]  fe_a, fe_b, fe_s, fe_m, fe2_a, fe2_b, fe2_s;
    logic [31:0] pre2_a, pre2_b, pre2_s;                          // second lane's operands, read early too

    function automatic logic [31:0] fwd(input logic [5:0] fe, input logic [31:0] pre);
        if      (m2.valid && m2.rf_we && fe[5])        fwd = m2.rf_val;
        else if (m.valid && m.rf_we && (!m.ld || m.fast) && fe[4]) fwd = m.rf_val;
        else if (m.valid && m.up_we && fe[3])          fwd = m.up_val;
        else if (w2.valid && w2.rf_we && fe[2])        fwd = w2.rf_val;
        else if (w.valid && w.rf_we && fe[1])          fwd = w.rf_val;
        else if (w.valid && w.up_we && fe[0])          fwd = w.up_val;
        else                                           fwd = pre;
    endfunction

    logic [6:0] ms_ridx;
    logic       ms_ruse;
    wire [31:0] e_va = fwd(fe_a, pre_a);
    wire [31:0] e_vb = fwd(fe_b, pre_b);
    wire [31:0] e_vs = fwd(fe_s, pre_s);
    wire [31:0] e_vm = fwd(fe_m, pre_m);

    // Second lane: executes in the cycle the first lane's instruction completes.
    logic        x_rd_ra, x_rd_rb, x_rd_rs, x_rd_ca_unused, x_ok_unused, x_wr_en, x_cr_we, x_ca_we, x_ca;
    logic [4:0]  x_wr_idx;
    logic [2:0]  x_cr_fld;
    logic [3:0]  x_cr_val;
    logic [31:0] x_val;
    ppc_alu2 u_alu2 (
        .insn(e2_insn), .va(fwd(fe2_a, pre2_a)), .vb(fwd(fe2_b, pre2_b)), .vs(fwd(fe2_s, pre2_s)),
        .xer_so(xer[31]), .xer_ca(xer[29]),
        .ok(x_ok_unused), .rd_ra(x_rd_ra), .rd_rb(x_rd_rb), .rd_rs(x_rd_rs), .rd_ca(x_rd_ca_unused),
        .wr_en(x_wr_en), .wr_idx(x_wr_idx), .cr_we(x_cr_we), .cr_fld(x_cr_fld), .ca_we(x_ca_we),
        .wr_val(x_val), .cr_val(x_cr_val), .ca(x_ca)
    );

    // Which GPR fields does the EX instruction actually read? (for load-use stalls)
    wire uses_ra, uses_rb, uses_rs;
    assign {uses_ra, uses_rb, uses_rs} = ppc_pkg::gpr_uses(e_insn);

    wire ld_use = e_valid && m.valid && m.ld && !m.fast &&
                  ((uses_ra && fe_a[4]) || (uses_rb && fe_b[4]) ||
                   (uses_rs && fe_s[4]) || (ms_ruse && fe_m[4]) ||
                   (e2_valid && ((x_rd_ra && fe2_a[4]) || (x_rd_rb && fe2_b[4]) || (x_rd_rs && fe2_s[4]))));

    // ------------------------------------------------------------------
    // EX: execute
    // ------------------------------------------------------------------
    logic [31:0] next_pc, wa_val, wb_val, cr_n, xer_n, lr_n, ctr_n, spr_val, ea, st_data;
    logic [31:0] msr_n, srr0_n, srr1_n;
    logic        wa_en, wb_en, spr_we, srr_we, exc, int_ack_dec, retire, ms_active_n;
    logic        take_int, ctx_sync, sr_we, tlbie, mc_busy, icbi;
    logic [3:0]  sr_idx;
    logic        ld, st, ld_sext, ld_brev, ld_mrg, ld_acc, resv_set, resv_clr;
    logic [6:0]  wa_idx;
    logic [6:0]  ms_reg_n;
    logic [1:0]  ld_pos, fsize;
    logic [9:0]  spr_idx;
    logic [1:0]  msize;

    logic        base_go, ex_go;   // EX control, defined below with the stall logic

    // Swapped order: the second lane holds the older instruction (X), and
    // ppc_exec the younger (Y). X is committed in the cycle Y executes its
    // first step, whatever becomes of Y. An interrupt that Y's step would
    // take belongs before X instead: it is taken with X's address and X is
    // not executed.
    //
    // Y does not see X's CR result (ppc_pair makes sure it does not need it)
    // except when Y is a conditional branch: then Y completes as predicted,
    // and the prediction is checked in the next cycle against the CR that X
    // wrote (lb_*). If it was wrong, whatever is in EX by then is stopped
    // before it does anything and fetch is redirected.
    wire        take_int_pre = (irq | dec_pend) & msr[15] & ~e_ms_active;
    wire        sw_act  = e2_valid && e_swap;                    // X still to be committed
    wire        sw_int  = sw_act && take_int_pre;
    wire [4:0]  x_sh    = {x_cr_fld, 2'b00};
    wire [31:0] cr_x    = x_cr_we ? ((cr & ~(32'hF000_0000 >> x_sh)) | ({x_cr_val, 28'd0} >> x_sh)) : cr;
    logic        lb_valid, lb_bo4, lb_bo3, lb_ctr_ok, lb_ptk, lb_bias;
    logic [4:0]  lb_bi;
    logic [31:0] lb_pc, lb_insn;
    logic [BHT_BITS-1:0] lb_bidx;
    logic [BHT_HIST-1:0] lb_gh;
    wire         lb_taken = lb_ctr_ok && (lb_bo4 || (cr[5'd31 - lb_bi] == lb_bo3));
    wire         late_mis = lb_valid && (lb_taken != lb_ptk);
    wire [31:0]  lb_dest  = !lb_taken ? lb_pc + 32'd4
                          : lb_pc + {{16{lb_insn[15]}}, lb_insn[15:2], 2'b00};   // (never the absolute form: see ppc_pair)
    wire [31:0] e_pc_x  = sw_int ? e2_pc : e_pc;
    // If the decrementer expires on X's step, Y's step has to take the
    // interrupt, which it cannot know in the same cycle: both are sent back
    // to be fetched again and executed one at a time.
    wire        swap_blk = e_valid && sw_act && (dec_r == 32'd0);

    ppc_exec #(.PVR(PVR)) u_exec (
        .clk, .rst, .ex_en(base_go), .step(ex_go), .busy(mc_busy),
        .insn(e_insn), .pc(e_pc_x),
        .va(e_va), .vb(e_vb), .vs(e_vs), .v_ms(e_vm),
        .ms_active(e_ms_active), .ms_reg(e_ms_reg), .resv, .resv_addr, .fpscr, .fpscr_n,
        .fp_a, .fp_b, .fp_lo, .fpt_we, .fpt_a, .fpt_b, .fplo_we, .fplo, .ra_idx, .rb_idx, .rs_idx, .ld_s2d,
        .cr, .xer, .lr, .ctr, .msr, .srr0, .srr1, .dec_r, .hid0, .hid1,
        .sprg0(sprg[0]), .sprg1(sprg[1]), .sprg2(sprg[2]), .sprg3(sprg[3]), .tb,
        .int_ext(irq), .int_dec(dec_pend),
        .isi(e_iflt | (e_imiss & e_nf_i)), .isi_bits(e_iflt ? e_ifbits : 32'h4000_0000),
        .xspr_valid, .xspr_rdata, .sr_rdata,
        .take_int, .ctx_sync, .sr_we, .sr_idx, .tlbie, .icbi,
        .msr_n, .srr_we, .srr0_n, .srr1_n, .exc, .int_ack_dec,
        .next_pc, .wa_en, .wa_idx, .wa_val, .wb_en, .wb_val,
        .cr_n, .xer_n, .lr_n, .ctr_n, .spr_we, .spr_idx, .spr_val,
        .retire, .ms_active_n, .ms_reg_n, .ms_ridx, .ms_ruse,
        .ld, .st, .ld_sext, .ld_brev, .ld_mrg, .ld_pos, .ld_acc, .fsize, .resv_set, .resv_clr,
        .msize, .ea, .st_data
    );

    wire e_iwalk   = e_imiss & ~e_nf_i & ~take_int;
    wire mem       = ld | st;
    wire e_dflt    = mem & (d_flt | (d_miss & e_nf_d));
    wire e_dwalk   = mem & d_miss & ~e_nf_d;
    wire mem_need  = mem & ~e_dflt;               // this step makes a data bus request
    assign base_go = e_valid && e_rdy && !ld_use && !swap_blk && !late_mis;
    wire need_walk = base_go && (e_iwalk | e_dwalk);

    // MEM completes when its response arrives (or at once if it made no request)
    wire m_memop   = m.valid && (m.ld || m.st);
    wire m_done    = !m_memop || dbus_rvalid;
    wire m_free    = !m.valid || m_done;

    // The walker may only start once MEM is empty, so the data bus is idle.
    assign wk_start = need_walk && !wk_busy && !m.valid;
    wire ex_try    = base_go && !need_walk && !wk_busy && !mc_busy && m_free;
    assign ex_go   = ex_try && (!mem_need || dbus_gnt);   // one architectural step happens this cycle
    wire dsi       = ex_go && e_dflt;
    wire ex_commit = ex_go && !e_dflt;
    wire [31:0] dec_n = (spr_we && ex_commit && spr_idx == 10'd22) ? spr_val : dec_r - 32'd1;
    // both sums are ready before it is known whether one or two steps complete
    (* keep = "true" *) wire [63:0] tb_p1 = tb + 64'd1;
    (* keep = "true" *) wire [63:0] tb_p2 = tb + 64'd2;
    (* keep = "true" *) wire [31:0] dec_n2 = dec_r - 32'd2;                           // (an instruction that writes DEC never shares a cycle)
    wire ms_cont   = ex_commit && ms_active_n;                    // multi-step instruction continues
    wire e_mis     = retire && !e_late && next_pc != e_pred_pc;    // (a late-checked branch is taken as predicted for now)
    wire redirect  = late_mis || swap_blk || (ex_go && (dsi || exc || ctx_sync || e_mis));
    wire [31:0] redirect_pc = late_mis ? lb_dest : swap_blk ? e2_pc : dsi ? ppc_pkg::exc_vector(msr, 20'h00300) : next_pc;
    wire irefetch  = wk_done && !wk_nf && e_iwalk;                // page now in the ITLB: fetch again
    // The second lane's instruction completes with the first lane's, unless
    // that one is redirected (exception, misprediction: the second is then on
    // the wrong path) or the decrementer expires between the two. In the
    // last case the second instruction has to be able to take the interrupt,
    // so it moves over to the first lane and executes there (demote).
    wire b_fin     = e2_valid && ex_go && (e_swap || retire);
    wire b_blk     = !e_swap && (dec_r == 32'd0);                 // (the first of the two never writes DEC)
    wire b_go      = b_fin && (e_swap ? !take_int_pre : (!redirect && !b_blk));
    wire demote    = b_fin && !e_swap && !redirect && b_blk;
    wire [31:0] cr_c  = (b_go && x_cr_we) ? ((cr_n & ~(32'hF000_0000 >> x_sh)) | ({x_cr_val, 28'd0} >> x_sh)) : cr_n;
    wire [31:0] xer_c = (b_go && x_ca_we) ? {xer_n[31:30], x_ca, xer_n[28:0]} : xer_n;
    wire hold      = e_valid && (!ex_go || ms_cont || (b_fin && b_blk));   // EX keeps an instruction

    // The flush reaches the cache the cycle after the step that asks for it
    // (registered: it fans out to every valid bit). Both causes also refetch
    // what follows, and that refetch is looked up in the cache a cycle later
    // still, after the valid bits have cleared.
    wire icache_flush_n = ex_commit && (icbi || (spr_we && spr_idx == 10'd1008 && spr_val[11]));
    always_ff @(posedge clk) icache_flush <= !rst && icache_flush_n;

    assign dbus_req   = wk_busy ? wk_req   : (ex_try && mem_need);
    assign dbus_addr  = wk_busy ? wk_addr  : d_pa;
    assign dbus_size  = wk_busy ? 2'd2     : msize;
    assign dbus_we    = wk_busy ? wk_we    : st;
    assign dbus_wdata = wk_busy ? wk_wdata : st_data;

    // ------------------------------------------------------------------
    // Front end
    // ------------------------------------------------------------------
    wire adv        = !hold && !redirect && !irefetch;            // ID moves to EX
    wire kill_front = redirect || irefetch || (adv && id_mis);    // everything younger than ID/EX is wrong-path
    wire f2_resp    = f2_valid && f2_pend && ibus_rvalid;
    wire f2_ready   = f2_valid && !f2_kill && (!f2_pend || ibus_rvalid);
    wire f2_mark    = f2_imiss | f2_iflt;
    wire [31:0] f2_w0 = f2_mark ? 32'd0 : f2_have ? f2_insn : ibus_rdata;
    wire [31:0] f2_w1 = f2_have ? f2_insn2 : ibus_rdata2;
    wire f2_got2    = f2_have ? f2_have2 : ibus_rvalid2;
    wire f2_push2   = f2_two && !f2_mark && f2_got2;
    // Two words were expected but one came (memory that is not cached):
    // fetch goes back for the second.
    wire f2_short   = f2_two && !f2_mark && !f2_got2;
    wire f2_take    = f2_ready && (fq_cnt <= 3'd2);                  // F2 moves into the queue (or is dropped: kill_front)
    // The fetch request leaves without waiting to hear whether EX redirects
    // fetch this cycle (that is known last of all, and the request still has
    // to get through the cache). If EX does, the request has gone out for the
    // wrong address: it is kept as a killed fetch, and the fetch from the new
    // address goes out as its response arrives.
    wire kill_early = irefetch || (!hold && id_mis);
    wire f2_dead    = f2_valid && f2_kill && f2_pend && ibus_rvalid;     // a killed fetch's response: F2 is free
    wire f1_can     = !kill_early && (!f2_valid || f2_dead || (f2_take && !f2_short));
    assign ibus_req  = f1_can && i_ok;
    assign ibus_addr = i_pa;
    wire f1_sent    = f1_can && (!i_ok || ibus_gnt);              // fetch issued, or marker created
    wire f1_go      = f1_sent && !redirect;                       //   and wanted

    // queue: entries leave from the front (to EX) and arrive at the back (from F2)
    wire [2:0] fq_pop = !(d_valid && !id_wait) ? 3'd0 : two_take ? 3'd2 : 3'd1;   // if ID moves to EX (adv)
    fq_t fq_p0, fq_p1;
    // each word's pairing class and branch counter, as it enters the queue
    ppc_pkg::pclass_t pk0, pk1;
    for (genvar g = 0; g < 2; g++) begin : g_cls
        wire [31:0] w = (g == 0) ? f2_w0 : f2_w1;
        logic s_ok, s_wr_en, s_ca_we, s_cr_we, s_rd_ra, s_rd_rb, s_rd_rs, s_rd_ca, s_ca_unused;
        logic [4:0] s_wr_idx; logic [2:0] s_crf_unused; logic [31:0] s_val_unused; logic [3:0] s_crv_unused;
        ppc_pkg::pclass_t k;
        ppc_alu2 u_dec (
            .insn(w), .va(32'd0), .vb(32'd0), .vs(32'd0), .xer_so(1'b0), .xer_ca(1'b0),
            .ok(s_ok), .rd_ra(s_rd_ra), .rd_rb(s_rd_rb), .rd_rs(s_rd_rs), .rd_ca(s_rd_ca),
            .wr_en(s_wr_en), .wr_idx(s_wr_idx), .cr_we(s_cr_we), .cr_fld(s_crf_unused), .ca_we(s_ca_we),
            .wr_val(s_val_unused), .cr_val(s_crv_unused), .ca(s_ca_unused)
        );
        ppc_pclass u_cls (.insn(w), .s_ok, .s_wr_en, .s_ca_we, .s_cr_we, .s_rd_ra, .s_rd_rb, .s_rd_rs, .s_rd_ca, .s_wr_idx, .k);
    end
    assign pk0 = g_cls[0].k;
    assign pk1 = g_cls[1].k;
    wire [BHT_BITS-1:0] f2_bidx0 = f2_pc[2 +: BHT_BITS] ^ {ghist, {(BHT_BITS-BHT_HIST){1'b0}}};
    wire [BHT_BITS-1:0] f2_bidx1 = f2_bidx0 ^ BHT_BITS'(1);        // (the second word is at an odd word address)
    always_comb begin
        fq_p0 = '0; fq_p1 = '0;
        fq_p0.k = pk0; fq_p0.bidx = 12'(f2_bidx0); fq_p0.bht = bht[f2_bidx0];
        fq_p1.k = pk1; fq_p1.bidx = 12'(f2_bidx1); fq_p1.bht = bht[f2_bidx1];
        fq_p0.pc = f2_pc;          fq_p0.insn = f2_w0;  fq_p0.npc = f2_npc_a;  fq_p0.ifbits = f2_ifbits;
        fq_p0.seq = !f2_bhit_a;    fq_p0.imiss = f2_imiss; fq_p0.iflt = f2_iflt;
        fq_p0.bhit = f2_bhit_a;    fq_p0.bstr = f2_bstr;
        fq_p1.pc = f2_pc + 32'd4;  fq_p1.insn = f2_w1;  fq_p1.npc = f2_npc_b;
        fq_p1.seq = !f2_bhit_b;    fq_p1.bhit = f2_bhit_b; fq_p1.bstr = f2_bstr;
    end
    // Whether ID moves is known late in the cycle (it depends on EX), so both
    // outcomes are worked out and that signal only selects between them.
    wire [2:0] fq_push = f2_take ? (f2_push2 ? 3'd2 : 3'd1) : 3'd0;
    wire [2:0] fq_cnt_s = fq_cnt + fq_push;                       // ID stays
    wire [2:0] fq_cnt_a = fq_cnt - fq_pop + fq_push;              // ID moves
    fq_t fq_s [4], fq_a [4];
    always_comb
        for (int i = 0; i < 4; i++) begin
            fq_s[i] = (3'(i) == fq_cnt) ? fq_p0 : (3'(i) == fq_cnt + 3'd1) ? fq_p1 : fq[i];
            if      (3'(i) + fq_pop <  fq_cnt)         fq_a[i] = fq[2'(3'(i) + fq_pop)];
            else if (3'(i) + fq_pop == fq_cnt)         fq_a[i] = fq_p0;
            else                                       fq_a[i] = fq_p1;
        end

    wire [31:0] d_fbits_x = d_flt ? d_fbits : 32'h4000_0000;

    ppc_mmu u_mmu (
        .clk, .rst, .msr,
        .i_ea(pc_f), .i_pa, .i_ok, .i_miss, .i_flt, .i_fbits,
        .d_ea(ea), .d_store(st), .d_pa, .d_ok, .d_miss, .d_flt, .d_fbits,
        .g_ea(pk_va), .g_rpn,
        .wk_start, .wk_instr(e_iwalk), .wk_store(st), .wk_ea(e_iwalk ? e_pc : ea),
        .wk_busy, .wk_done, .wk_nf, .wk_req, .wk_we, .wk_addr, .wk_wdata,
        .wk_gnt(dbus_gnt), .wk_rvalid(dbus_rvalid), .wk_rdata(dbus_rdata),
        .spr_idx, .spr_rdata(xspr_rdata), .spr_rvalid(xspr_valid),
        .spr_we(spr_we & ex_commit), .spr_wdata(spr_val),
        .sr_idx, .sr_rdata, .sr_we(sr_we & ex_commit), .sr_wdata(e_vs),
        .tlbie(tlbie & ex_commit), .tlbie_ea(e_vb),
        .dsi_we(dsi), .dsisr_in(d_fbits_x | (st ? 32'h0200_0000 : 32'h0)), .dar_in(ea)
    );

    // ------------------------------------------------------------------
    // MEM
    // ------------------------------------------------------------------
    // ------------------------------------------------------------------
    // Early load value
    //
    // A load's value normally arrives from the data bus while the load is in
    // MEM, too late in that cycle to forward, so an instruction that uses it
    // waits a cycle. To avoid that for most loads, the address a load in ID
    // will have, unless its base or index register is still being computed
    // in EX, is worked out there and the data cache is read at it on the
    // side (pk_addr, every cycle, for whatever is in ID). In any cycle the
    // word read the cycle before is the value of the load in EX if
    //   - that really was its address (pk_ea == ea),
    //   - the set read holds the line of its physical address, valid and not
    //     being written when it was read (pk_ok, pk_line),
    //   - the step ahead of it (in EX when the cache was read, in MEM now)
    //     was not a store to the same cache line: that store's data reaches
    //     the cache a cycle too late for the read. (Stores before that one
    //     are in the cache, or were being written into it during the read,
    //     which clears pk_ok.)
    //   - the access lies inside one word and is not a later step that
    //     merges into an earlier one.
    // Then the value goes into MEM as an ordinary result (m.fast) and can be
    // forwarded from there. The load still makes its bus request and takes
    // its architectural result from the response, as before; nothing about
    // when EX completes depends on this path.
    // ------------------------------------------------------------------
    wire [31:0] d_simm  = {{16{d_insn[15]}}, d_insn[15:0]};
    // (results sitting in MEM are forwarded into this address; what EX is
    // computing this cycle is not, so a load whose base comes from the
    // instruction just ahead of it gets no early value)
    // The cache is indexed by physical address. Under a BAT or with
    // translation off, the address bits that pick the set are the same before
    // and after translation; for a page-mapped address they come from the
    // data TLB entry the address selects. Which case applies is guessed from
    // the mode (user: pages; supervisor: BAT), since working it out takes too
    // long here. A wrong guess reads the wrong set and fails the check below.
    logic [31:0] pk_va;                                           // the load's effective address, if nothing changes
    logic [19:0] g_rpn;
    wire         g_page = msr[4] && msr[14];
    function automatic logic [31:0] pk_fwd(input logic [6:0] idx, input logic [31:0] v);
        if      (m2.valid && m2.rf_we && {2'b0, m2.rf_idx} == idx)             pk_fwd = m2.rf_val;
        else if (m.valid && m.rf_we && (!m.ld || m.fast) && m.rf_idx == idx)   pk_fwd = m.rf_val;
        else if (m.valid && m.up_we && {2'b0, m.up_idx} == idx)                pk_fwd = m.up_val;
        else                                                                   pk_fwd = v;
    endfunction
    assign pk_va   = ((d_insn[20:16] == 5'd0) ? 32'd0 : pk_fwd(rd_ra, rd_a)) + ((d_opcd == 6'd31) ? pk_fwd(rd_rb, rd_b) : d_simm);
    assign pk_addr = {g_page ? g_rpn : pk_va[31:12], pk_va[11:0]};
    wire [2:0]  f_nb    = (msize == 2'd2) ? 3'd4 : (msize == 2'd1) ? 3'd2 : 3'd1;
    wire        f_split = ({1'b0, ea[1:0]} + f_nb) > 3'd4;
    wire [2:0]  f_lane  = 3'd4 - {1'b0, ea[1:0]} - f_nb;
    wire [4:0]  f_sh    = {f_lane[1:0], 3'b000};
    wire [31:0] f_mask  = (msize == 2'd2) ? 32'hFFFF_FFFF : (msize == 2'd1) ? 32'h0000_FFFF : 32'h0000_00FF;
    wire [31:0] f_data  = (pk_word >> f_sh) & f_mask;
    wire        f_store = m.valid && m.st &&
                          ((m.pa[31:5] == d_pa[31:5]) || (m.ea[4:2] == 3'd7 && m.ea[1:0] != 2'd0));   // (physical: two addresses can map to one line; or it may run into the next line)
    wire        fast_ok = ld && pk_ok && (pk_ea == ea) && (pk_line == d_pa[31:5]) &&
                          !f_store && !f_split && !ld_mrg && !ld_acc;
    wire [31:0] fast_val = ppc_pkg::ld_result(f_data, fsize, ld_sext, ld_brev, 1'b0, 2'd0, 1'b0, 32'd0, ld_s2d);

    wire [31:0] m_ld_val = ppc_pkg::ld_result(dbus_rdata, m.fsize, m.sext, m.brev, m.mrg, m.pos, m.acc, m.rf_val, m.s2d);

    // ------------------------------------------------------------------
    // WB / trace
    // ------------------------------------------------------------------
    assign tr_valid  = w.valid;
    assign tr_pc     = w.pc;      assign tr_insn   = w.insn;
    assign tr_rf_we  = w.rf_we;   assign tr_rf_idx = w.rf_idx;  assign tr_rf_val = w.rf_val;
    assign tr_up_we  = w.up_we;   assign tr_up_idx = w.up_idx;  assign tr_up_val = w.up_val;
    assign tr_cr = w.cr; assign tr_xer = w.xer; assign tr_lr = w.lr; assign tr_ctr = w.ctr;
    assign tr_msr = w.msr; assign tr_exc = w.exc;
    assign tr2_valid = w2.valid;  assign tr2_pc = w2.pc;  assign tr2_insn = w2.insn;
    assign tr2_rf_we = w2.rf_we;  assign tr2_rf_idx = w2.rf_idx;  assign tr2_rf_val = w2.rf_val;
    assign tr2_first = w2.first;
    assign tr2_cr = w2.cr; assign tr2_xer = w2.xer; assign tr2_lr = w2.lr; assign tr2_ctr = w2.ctr; assign tr2_msr = w2.msr;
    assign tr_st = w.st; assign tr_st_addr = w.ea; assign tr_st_data = w.st_data; assign tr_st_size = w.size;

    // ------------------------------------------------------------------
    // Sequential
    // ------------------------------------------------------------------
    // Predictor updates. The target buffer follows ID: whenever ID has to
    // redirect fetch it records (or removes) the entry for that PC. The
    // counter of a conditional branch is updated the cycle after it executes.
    // An entry has one bit of hysteresis for conditional branches: it becomes
    // "strong" when ID agrees with it, and a strong entry survives one
    // not-taken prediction (a loop's exit) instead of being removed.
    wire btb_firm = d_valid && !id_mis && d_cond && id_taken && d_bhit && !d_bstr;
    wire btb_keep = d_cond && d_bhit && d_bstr;
    wire btb_we = !rst && adv && !id_wait && ((id_mis && (id_taken || d_bhit)) || btb_firm);
    wire [BTB_W-1:0] btb_wd = {id_taken | (id_mis & btb_keep), id_ret, d_pc[2], d_pc[3 + BTB_BITS +: BTB_TAGW],
                               id_target[2 +: BTB_TGTW], !id_mis};
    always_ff @(posedge clk)
        if (btb_we) btb[d_pc[3 +: BTB_BITS]] <= btb_wd;
    always_ff @(posedge clk)
        if (btb_we) bts[d_pc[3 +: BTS_BITS]] <= {d_pc[3 + BTS_BITS +: BTB_BITS - BTS_BITS], btb_wd};
    // read for the PC that F1 holds next: ID's target when ID redirects fetch,
    // otherwise the next sequential/predicted PC. (After a redirect from EX the
    // first fetch uses the small copy: btb_ra will not match.)
    // (The enable leaves out whether fetch is being redirected this cycle: a
    // read made then is for a PC that F1 will not hold, and is not used.)
    wire                 btb_en = ((!f2_valid || f2_dead || (f2_ready && fq_cnt <= 3'd2 && !f2_short)) && (!i_ok || ibus_gnt)) || id_mis;
    wire [BTB_BITS-1:0]  btb_rx = id_mis ? id_npc[3 +: BTB_BITS] : f_npc[3 +: BTB_BITS];
    always_ff @(posedge clk) if (btb_en) btb_m <= btb[btb_rx];
    always_ff @(posedge clk) if (btb_en) begin btb_byp <= btb_we && d_pc[3 +: BTB_BITS] == btb_rx; btb_bd <= btb_wd; end
    always_ff @(posedge clk) if (rst) btb_ra <= '0; else if (btb_en) btb_ra <= btb_rx;

    logic                bu_valid, bu_agree;
    logic [BHT_BITS-1:0] bu_idx;
    wire  [1:0]          bu_old = bht[bu_idx];
    wire  [1:0]          bu_new = bu_agree ? ((bu_old == 2'b11) ? 2'b11 : bu_old + 2'd1)
                                           : ((bu_old == 2'b00) ? 2'b00 : bu_old - 2'd1);
    always_ff @(posedge clk) if (bu_valid && !rst) bht[bu_idx] <= bu_new;

    // Direction history: ID shifts in its prediction as a conditional branch
    // moves to EX; EX corrects that bit if the prediction was wrong (nothing
    // younger has shifted in by then).
    wire [BHT_HIST-1:0] ghist_n = (adv && !id_wait && d_cond) ? {ghist[BHT_HIST-2:0], id_taken} : ghist;

    // Register file write ports. If both write the same register the main
    // result wins.
    wire rf_main_we = !rst && w.valid && w.rf_we;
    wire rf_up_we   = !rst && w.valid && w.up_we && !(w.rf_we && w.rf_idx == {2'b0, w.up_idx});
    wire rf2_we     = !rst && w2.valid && w2.rf_we;                // the youngest: wins over both

    // Early register file read (see the EX operand comment above).
    logic [6:0] dn_ra, dn_rb, dn_rs, dn_ms, mn_ra, mn_rb, mn_rs, mn_ms;
    logic       dn_ruse_unused, mn_ruse_unused;
    logic [5:0] dn_fp_unused, mn_fp_unused;
    ppc_ridx u_ridx_d (                                 // the instruction in ID, first step
        .insn(d_insn), .ms_active(1'b0), .ms_reg(7'd0),
        .ra_idx(dn_ra), .rb_idx(dn_rb), .rs_idx(dn_rs), .ms_ridx(dn_ms), .ms_ruse(dn_ruse_unused),
        .fp_aform(dn_fp_unused[0]), .fp_3op(dn_fp_unused[1]), .fp_2op(dn_fp_unused[2]),
        .fp_1op(dn_fp_unused[3]), .fp_cmpi(dn_fp_unused[4]), .fp_arith(dn_fp_unused[5])
    );
    // the instruction in EX, its expected next step (step counter + 1)
    wire [6:0] ms_reg_p = ((e_opcd == 6'd46 || e_opcd == 6'd47) ? {2'b0, e_ms_active ? e_ms_reg[4:0] : e_rs}
                                                                 : (e_ms_active ? e_ms_reg : 7'd0)) + 7'd1;
    logic [6:0] mp_ra, mp_rb, mp_rs, mp_ms;
    logic       mp_ruse_unused;
    logic [5:0] mp_fp_unused;
    ppc_ridx u_ridx_p (
        .insn(e_insn), .ms_active(1'b1), .ms_reg(ms_reg_p),
        .ra_idx(mp_ra), .rb_idx(mp_rb), .rs_idx(mp_rs), .ms_ridx(mp_ms), .ms_ruse(mp_ruse_unused),
        .fp_aform(mp_fp_unused[0]), .fp_3op(mp_fp_unused[1]), .fp_2op(mp_fp_unused[2]),
        .fp_1op(mp_fp_unused[3]), .fp_cmpi(mp_fp_unused[4]), .fp_arith(mp_fp_unused[5])
    );
    ppc_ridx u_ridx_m (                                 // the instruction in EX, the next step it asks for
        .insn(e_insn), .ms_active(1'b1), .ms_reg(ms_reg_n),
        .ra_idx(mn_ra), .rb_idx(mn_rb), .rs_idx(mn_rs), .ms_ridx(mn_ms), .ms_ruse(mn_ruse_unused),
        .fp_aform(mn_fp_unused[0]), .fp_3op(mn_fp_unused[1]), .fp_2op(mn_fp_unused[2]),
        .fp_1op(mn_fp_unused[3]), .fp_cmpi(mn_fp_unused[4]), .fp_arith(mn_fp_unused[5])
    );
    // value the register file will hold for idx after this clock edge
    function automatic logic [31:0] rf_next(input logic [6:0] idx, input logic [31:0] cur);
        if      (rf2_we && {2'b0, w2.rf_idx} == idx)   rf_next = w2.rf_val;
        else if (rf_main_we && w.rf_idx == idx)        rf_next = w.rf_val;
        else if (rf_up_we && {2'b0, w.up_idx} == idx)  rf_next = w.up_val;
        else                                           rf_next = cur;
    endfunction
    // forwarding matches for idx next cycle: MEM takes EX's destinations if it
    // is free (else keeps its own), WB takes MEM's
    logic [6:0] wa_idx_w;
    assign wa_idx_w = wa_idx;
    function automatic logic [5:0] fe_next(input logic [6:0] idx);
        fe_next[5] = m_free ? ({2'b0, x_wr_idx} == idx) : ({2'b0, m2.rf_idx} == idx);
        fe_next[4] = m_free ? (wa_idx_w == idx)         : (m.rf_idx == idx);
        fe_next[3] = m_free ? ({2'b0, e_ra} == idx)     : ({2'b0, m.up_idx} == idx);
        fe_next[2] = ({2'b0, m2.rf_idx} == idx);
        fe_next[1] = (m.rf_idx == idx);
        fe_next[0] = ({2'b0, m.up_idx} == idx);
    endfunction
    // read indices of the second lane's instruction, should it move to the first lane
    logic [6:0] xn_ra, xn_rb, xn_rs, xn_ms;
    logic       xn_ruse_unused;
    logic [5:0] xn_fp_unused;
    ppc_ridx u_ridx_x (
        .insn(e2_insn), .ms_active(1'b0), .ms_reg(7'd0),
        .ra_idx(xn_ra), .rb_idx(xn_rb), .rs_idx(xn_rs), .ms_ridx(xn_ms), .ms_ruse(xn_ruse_unused),
        .fp_aform(xn_fp_unused[0]), .fp_3op(xn_fp_unused[1]), .fp_2op(xn_fp_unused[2]),
        .fp_1op(xn_fp_unused[3]), .fp_cmpi(xn_fp_unused[4]), .fp_arith(xn_fp_unused[5])
    );
    // second lane: always the three GPR fields
    wire [6:0]  d2_ra7 = {2'b0, d2_insn[20:16]}, d2_rb7 = {2'b0, d2_insn[15:11]}, d2_rs7 = {2'b0, d2_insn[25:21]};
    wire [6:0]  e2_ra7 = {2'b0, e2_insn[20:16]}, e2_rb7 = {2'b0, e2_insn[15:11]}, e2_rs7 = {2'b0, e2_insn[25:21]};
    wire [6:0]  rd_ra = e_rdy ? dn_ra : e_ra_idx;
    wire [6:0]  rd_rb = e_rdy ? dn_rb : e_rb_idx;
    wire [6:0]  rd_rs = e_rdy ? dn_rs : e_rs_idx;
    wire [6:0]  rd_ms = e_rdy ? dn_ms : e_ms_idx;
    wire [31:0] rd_a  = rf_next(rd_ra, rf_read(rd_ra));
    wire [31:0] rd_b  = rf_next(rd_rb, rf_read(rd_rb));
    wire [31:0] rd_s  = rf_next(rd_rs, rf_read(rd_rs));
    wire [31:0] rd_m  = rf_next(rd_ms, rf_read(rd_ms));
    wire [31:0] rp_a  = rf_next(mp_ra, rf_read(mp_ra));
    wire [31:0] rp_b  = rf_next(mp_rb, rf_read(mp_rb));
    wire [31:0] rp_s  = rf_next(mp_rs, rf_read(mp_rs));
    wire [31:0] rp_m  = rf_next(mp_ms, rf_read(mp_ms));
    always_ff @(posedge clk) if (rf_main_we) gpr[w.rf_idx]    <= w.rf_val;
    always_ff @(posedge clk) if (rf_up_we)   gpr_up[w.up_idx] <= w.up_val;
    always_ff @(posedge clk) if (rf2_we)     gpr2[w2.rf_idx]  <= w2.rf_val;

    always_ff @(posedge clk) begin
        if (rst) begin
            pc_f <= RESET_PC;
            f2_valid <= 0; f2_pend <= 0; f2_have <= 0; f2_kill <= 0; f2_imiss <= 0; f2_iflt <= 0;
            f2_pc <= 0; f2_insn <= 0; f2_insn2 <= 0; f2_have2 <= 0; f2_two <= 0; f2_ifbits <= 0; f2_npc_a <= 0; f2_npc_b <= 0;
            fq_cnt <= 0; for (int i = 0; i < 4; i++) fq[i] <= '0;
            e2_valid <= 0; e2_pc <= 0; e2_insn <= 0; m2 <= '0; w2 <= '0; e_swap <= 0; solo <= 0; e_late <= 0; e_ptk <= 0; e_gh <= 0;
            lb_valid <= 0; lb_bo4 <= 0; lb_bo3 <= 0; lb_ctr_ok <= 0; lb_ptk <= 0; lb_bias <= 0; lb_bi <= 0; lb_pc <= 0; lb_insn <= 0; lb_bidx <= 0; lb_gh <= 0;
            pre2_a <= 0; pre2_b <= 0; pre2_s <= 0; fe2_a <= 0; fe2_b <= 0; fe2_s <= 0;
            e_bp_cond <= 0; e_bp_pred <= 0; e_bp_bias <= 0; bu_valid <= 0; bu_idx <= 0; bu_agree <= 0;
            ghist <= 0; ras_sp <= 0; f2_bhit_a <= 0; f2_bhit_b <= 0; f2_bstr <= 0; e_bidx <= 0;
            e_valid <= 0; e_pc <= 0; e_insn <= 0; e_pred_pc <= 0;
            e_imiss <= 0; e_iflt <= 0; e_ifbits <= 0; e_nf_i <= 0; e_nf_d <= 0;
            e_ms_active <= 0; e_ms_reg <= 0;
            m <= '0; w <= '0; for (int i = 0; i < 32; i++) gpr_sel[i] <= 2'b00;
            e_ra_idx <= 0; e_rb_idx <= 0; e_rs_idx <= 0; e_ms_idx <= 0; e_rdy <= 1;
            pk_ea <= 0;
            pre_a <= 0; pre_b <= 0; pre_s <= 0; pre_m <= 0; fe_a <= 0; fe_b <= 0; fe_s <= 0; fe_m <= 0;
            cr <= 0; xer <= 0; lr <= 0; ctr <= 0; msr <= 0;
            srr0 <= 0; srr1 <= 0; dec_r <= 32'hFFFF_FFFF; hid0 <= 0; hid1 <= 0;
            for (int i = 0; i < 4; i++) sprg[i] <= 0;
            fpscr <= 0;
            resv <= 0; resv_addr <= 0; fp_a <= 0; fp_b <= 0; fp_lo <= 0;
            tb <= 0; dec_pend <= 0;
            instret <= 0; cycles <= 0; stall_ld_use <= 0; flush_branch <= 0;
        end else begin
            cycles <= cycles + 64'd1;
            if (ld_use)   stall_ld_use <= stall_ld_use + 64'd1;
            if (redirect) flush_branch <= flush_branch + 64'd1;

            // ---- WB ----
            if (w.valid) begin
                // (the two register file banks are written below)
                if (w.rf_we && w.rf_idx[6:5] == 2'b00) gpr_sel[w.rf_idx[4:0]] <= 2'b00;
                if (rf_up_we) gpr_sel[w.up_idx] <= 2'b01;
                if (rf2_we)   gpr_sel[w2.rf_idx] <= 2'b10;
                instret <= instret + ((w.retire && !w.exc) ? 64'd1 : 64'd0) + (w2.valid ? 64'd1 : 64'd0);
            end

            // ---- MEM -> WB ----
            w <= m;
            w.valid <= m.valid && m_done;
            w2 <= m2;
            w2.valid <= m2.valid && m_done;
            if (m.ld) w.rf_val <= m_ld_val;

            // ---- EX -> MEM ----
            if (m_free) begin
                m.valid   <= ex_go;
                m.pc      <= e_pc_x;     m.insn   <= sw_int ? e2_insn : e_insn;
                m.rf_we   <= (wa_en | ld) & ~dsi;   m.ld <= ld & ~dsi;
                m.rf_idx  <= wa_idx;     m.rf_val <= fast_ok ? fast_val : wa_val;   m.fast <= ld & ~dsi & fast_ok;
                m.up_we   <= wb_en & ~dsi;  m.up_idx <= e_ra;    m.up_val <= wb_val;
                m.st      <= st & ~dsi;  m.ea     <= ea;      m.pa <= d_pa;  m.st_data <= st_data;
                m.size    <= msize;      m.sext   <= ld_sext; m.brev    <= ld_brev;
                m.mrg     <= ld_mrg;     m.pos    <= ld_pos;  m.acc     <= ld_acc;   m.fsize <= fsize;   m.s2d <= ld_s2d;
                m.retire  <= retire;
                m.cr  <= dsi ? (b_go ? cr_x : cr) : e_swap ? cr_c : cr_n;   m.xer <= dsi ? xer : xer_n;
                m.lr  <= dsi ? lr  : lr_n;   m.ctr <= dsi ? ctr : ctr_n;
                m.msr <= dsi ? ppc_pkg::exc_msr(msr) : msr_n;
                m.exc <= exc | dsi;
                m2.valid  <= b_go;
                m2.pc     <= e2_pc;      m2.insn  <= e2_insn;
                m2.rf_we  <= x_wr_en;    m2.rf_idx <= x_wr_idx;  m2.rf_val <= x_val;
                m2.first  <= e_swap;
                if (e_swap) begin m2.cr <= cr_x; m2.xer <= xer; m2.lr <= lr; m2.ctr <= ctr; m2.msr <= msr; end
                else begin m2.cr <= cr_c; m2.xer <= xer_c; m2.lr <= lr_n; m2.ctr <= ctr_n; m2.msr <= msr_n; end
            end

            if (wk_done && wk_nf) begin
                if (e_iwalk) e_nf_i <= 1; else e_nf_d <= 1;
            end
            if (ex_go) begin
                e_nf_i <= 0; e_nf_d <= 0;
                tb <= b_go ? tb_p2 : tb_p1;                   // one per step
                dec_r <= b_go ? dec_n2 : dec_n;
                if (int_ack_dec) dec_pend <= 0;
                if (!dec_r[31] && dec_n[31]) dec_pend <= 1;
                if (b_go && dec_r == 32'd1) dec_pend <= 1;     // expires on the second step
            end
            if (dsi) begin
                if (b_go) cr <= cr_x;                         // the older instruction's, in swapped order
                srr0 <= e_pc;
                srr1 <= ppc_pkg::exc_srr1(msr);
                msr  <= ppc_pkg::exc_msr(msr);
                e_ms_active <= 0; e_ms_reg <= 0;
            end else if (ex_commit) begin
                cr <= cr_c; xer <= xer_c; lr <= lr_n; ctr <= ctr_n; msr <= msr_n; fpscr <= fpscr_n;
                if (spr_we) case (spr_idx)
                    10'd26:  srr0 <= spr_val;
                    10'd27:  srr1 <= spr_val;
                    10'd272, 10'd273, 10'd274, 10'd275: sprg[spr_idx[1:0]] <= spr_val;
                    10'd284: tb[31:0]  <= spr_val;
                    10'd285: tb[63:32] <= spr_val;
                    10'd1008: hid0 <= spr_val;
                    10'd1009: hid1 <= spr_val;
                    default: ;
                endcase
                if (srr_we) begin srr0 <= srr0_n; srr1 <= srr1_n; end
                e_ms_active <= ms_active_n;
                e_ms_reg    <= ms_reg_n;
                if (resv_set) begin resv <= 1; resv_addr <= ea; end
                if (resv_clr) resv <= 0;
                if (fpt_we) begin fp_a <= fpt_a; fp_b <= fpt_b; end
                if (fplo_we) fp_lo <= fplo;
            end

            pk_ea <= pk_va;

            // ---- early register file read for the step in EX next cycle ----
            if (!e_rdy) begin                                 // read cycle of a later step
                pre_a <= rd_a; pre_b <= rd_b; pre_s <= rd_s; pre_m <= rd_m;
                fe_a <= fe_next(e_ra_idx); fe_b <= fe_next(e_rb_idx); fe_s <= fe_next(e_rs_idx); fe_m <= fe_next(e_ms_idx);
                e_rdy <= 1;
            end else if (demote) begin                        // second lane's instruction comes over: read next cycle
                e_ra_idx <= xn_ra; e_rb_idx <= xn_rb; e_rs_idx <= xn_rs; e_ms_idx <= xn_ms;
                e_rdy <= 0;
            end else if (ms_cont && ms_reg_n == ms_reg_p) begin   // next step, as expected: already read
                e_ra_idx <= mp_ra; e_rb_idx <= mp_rb; e_rs_idx <= mp_rs; e_ms_idx <= mp_ms;
                pre_a <= rp_a; pre_b <= rp_b; pre_s <= rp_s; pre_m <= rp_m;
                fe_a <= fe_next(mp_ra); fe_b <= fe_next(mp_rb); fe_s <= fe_next(mp_rs); fe_m <= fe_next(mp_ms);
            end else if (ms_cont) begin                       // some other step: new indices, read next cycle
                e_ra_idx <= mn_ra; e_rb_idx <= mn_rb; e_rs_idx <= mn_rs; e_ms_idx <= mn_ms;
                e_rdy <= 0;
            end else if (hold) begin                          // waiting: follow WB's writes
                pre_a <= rf_next(e_ra_idx, pre_a); pre_b <= rf_next(e_rb_idx, pre_b);
                pre_s <= rf_next(e_rs_idx, pre_s); pre_m <= rf_next(e_ms_idx, pre_m);
                fe_a <= fe_next(e_ra_idx); fe_b <= fe_next(e_rb_idx); fe_s <= fe_next(e_rs_idx); fe_m <= fe_next(e_ms_idx);
            end else begin                                    // the instruction in ID (if it moves to EX)
                e_ra_idx <= dn_ra; e_rb_idx <= dn_rb; e_rs_idx <= dn_rs; e_ms_idx <= dn_ms;
                pre_a <= rd_a; pre_b <= rd_b; pre_s <= rd_s; pre_m <= rd_m;
                fe_a <= fe_next(dn_ra); fe_b <= fe_next(dn_rb); fe_s <= fe_next(dn_rs); fe_m <= fe_next(dn_ms);
            end
            if (redirect || irefetch) e_rdy <= 1;
            // second lane: read with the instruction moving from ID; follow WB while it waits
            if (e_rdy && !hold) begin
                pre2_a <= rf_next(d2_ra7, rf_read(d2_ra7)); pre2_b <= rf_next(d2_rb7, rf_read(d2_rb7));
                pre2_s <= rf_next(d2_rs7, rf_read(d2_rs7));
                fe2_a <= fe_next(d2_ra7); fe2_b <= fe_next(d2_rb7); fe2_s <= fe_next(d2_rs7);
            end else begin
                pre2_a <= rf_next(e2_ra7, pre2_a); pre2_b <= rf_next(e2_rb7, pre2_b); pre2_s <= rf_next(e2_rs7, pre2_s);
                fe2_a <= fe_next(e2_ra7); fe2_b <= fe_next(e2_rb7); fe2_s <= fe_next(e2_rs7);
            end

            // ---- branch counter update request (applied next cycle) ----
            bu_valid <= ex_go && retire && !exc && !dsi && e_bp_cond && !e_late;
            bu_idx   <= e_bidx;
            bu_agree <= ((e_bp_pred ^ (next_pc != e_pred_pc)) == e_bp_bias);   // actual direction vs the static rule
            if (ex_go && retire && !exc && !dsi && e_bp_cond && e_mis) ghist[0] <= ~ghist[0];

            // ---- a branch that executed beside the compare it tests: checked now ----
            lb_valid <= ex_go && retire && !exc && e_late;
            lb_bo4 <= e_insn[25]; lb_bo3 <= e_insn[24]; lb_bi <= e_insn[20:16];
            lb_ctr_ok <= e_insn[23] | ((ctr != 32'd1) ^ e_insn[22]);
            lb_ptk <= e_ptk; lb_bias <= e_bp_bias; lb_pc <= e_pc; lb_insn <= e_insn; lb_bidx <= e_bidx; lb_gh <= e_gh;
            if (lb_valid) begin
                bu_valid <= 1; bu_idx <= lb_bidx; bu_agree <= (lb_taken == lb_bias);
                if (late_mis) ghist <= {lb_gh[BHT_HIST-2:0], lb_taken};
            end

            if (swap_blk) solo <= 1;
            else if (ex_go && retire) solo <= 0;
            if (b_go && e_swap) e2_valid <= 0;                // committed; the younger one may have steps left

            // ---- front end ----
            if (f2_resp) begin
                f2_pend <= 0;
                if (f2_kill) f2_valid <= 0;
                else begin f2_have <= 1; f2_insn <= ibus_rdata; f2_insn2 <= ibus_rdata2; f2_have2 <= ibus_rvalid2; end
            end
            if (f2_take) begin
                f2_valid <= 0;
                if (f2_short) pc_f <= f2_pc + 32'd4;
            end
            if (kill_front) begin
                if (f2_valid && f2_pend && !ibus_rvalid) f2_kill <= 1;    // response still to come
                else f2_valid <= 0;
            end
            // the queue: drop fq_pop entries from the front, append what F2 delivers
            fq_cnt <= kill_front ? 3'd0 : adv ? fq_cnt_a : fq_cnt_s;
            for (int i = 0; i < 4; i++) fq[i] <= adv ? fq_a[i] : fq_s[i];
            if (redirect || irefetch) begin
                pc_f <= redirect ? redirect_pc : e_pc;
                e_valid <= 0; e2_valid <= 0;
            end else if (demote) begin
                // the second lane's instruction becomes the first lane's
                e_pc <= e2_pc; e_insn <= e2_insn; e_pred_pc <= e2_pc + 32'd4;
                e_imiss <= 0; e_iflt <= 0; e_bp_cond <= 0;
                e2_valid <= 0;
            end else if (adv && id_wait) begin
                e_valid <= 0; e2_valid <= 0;                  // a bubble; the bctr stays in ID
            end else if (adv) begin
                ghist <= ghist_n;
                if (d_valid && id_taken && id_ret) ras_sp <= ras_sp - 1'b1;
                if (d_valid && id_call) begin ras[ras_sp + 1'b1] <= d_pc[31:2] + 30'd1; ras_sp <= ras_sp + 1'b1; end
                e_bidx <= d_bidx; e_late <= swap_take && q_late; e_ptk <= id_taken; e_gh <= ghist;
                e_valid <= d_valid; e_pc <= d_pc; e_insn <= d_insn;
                e_imiss <= d_imiss; e_iflt <= d_iflt; e_ifbits <= d_ifbits;
                e_pred_pc <= id_npc;
                e_bp_cond <= d_cond; e_bp_pred <= d_bcpred; e_bp_bias <= d_bias;
                e2_valid <= two_take; e_swap <= swap_take; e2_pc <= d2_pc; e2_insn <= d2_insn;
                if (id_mis) pc_f <= id_npc;
            end
            if (f1_sent && redirect && i_ok) begin
                f2_valid <= 1; f2_pend <= 1; f2_have <= 0; f2_kill <= 1;   // issued for the wrong path
            end
            if (f1_go) begin
                // a fetch that cannot be translated yet becomes a marker (no bus request)
                f2_valid <= 1; f2_pc <= pc_f; f2_pend <= i_ok; f2_have <= 0; f2_kill <= 0;
                f2_npc_a <= f_npc_a; f2_npc_b <= f_npc_b; f2_two <= f_two;
                f2_bhit_a <= f_bhit_a; f2_bhit_b <= f_use1; f2_bstr <= btb_e[0];
                f2_imiss <= i_miss; f2_iflt <= i_flt; f2_ifbits <= i_fbits;
                pc_f <= f_npc;
            end
        end
    end
    // ------------------------------------------------------------------
    // Cycle accounting (simulation only; print with +pipestats)
    //
    // Every cycle is charged to exactly one cause, so the causes add up to
    // the cycle count. A cycle in which EX completes a step is "retire" or
    // "extra step"; otherwise it is charged to whatever is holding EX up, or,
    // if EX is empty, to why the front end has nothing for it.
    // ------------------------------------------------------------------
`ifdef VERILATOR
    // the registered forwarding matches must equal the comparisons they replace
    function automatic logic [5:0] fe_now(input logic [6:0] idx);
        fe_now = {{2'b0, m2.rf_idx} == idx, m.rf_idx == idx, {2'b0, m.up_idx} == idx,
                  {2'b0, w2.rf_idx} == idx, w.rf_idx == idx, {2'b0, w.up_idx} == idx};
    endfunction
    always_ff @(posedge clk) begin
        if (!rst && e_valid && e_rdy &&
            (fe_a != fe_now(e_ra_idx) || fe_b != fe_now(e_rb_idx) || fe_s != fe_now(e_rs_idx) || fe_m != fe_now(e_ms_idx)))
            $fatal(1, "ppc_pipe: registered forwarding match is wrong at pc %h", e_pc);
        if (!rst && e2_valid && e_rdy &&
            (fe2_a != fe_now(e2_ra7) || fe2_b != fe_now(e2_rb7) || fe2_s != fe_now(e2_rs7)))
            $fatal(1, "ppc_pipe: registered forwarding match (second lane) is wrong at pc %h", e2_pc);
        if (!rst && e2_valid && !e_valid) $fatal(1, "ppc_pipe: second lane occupied without the first");
        if (!rst && m.valid && m.ld && m.fast && dbus_rvalid && m_ld_val != m.rf_val)
            $fatal(1, "ppc_pipe: early load value %h differs from the bus's %h at pc %h", m.rf_val, m_ld_val, m.pc);
    end

    typedef enum int {
        C_RETIRE, C_MS_STEP, C_MS_READ, C_LD_USE, C_WALK, C_MUL, C_DIV, C_FPU, C_D_RESP, C_D_GNT, C_EX_OTHER,
        C_I_WAIT, C_E_MISP, C_E_EXC, C_E_SYNC, C_E_TAKEN, C_E_WALK, C_E_OTHER, C_N
    } cause_t;
    longint unsigned cyc [C_N];
    longint unsigned n_misp_bc, n_misp_ind, n_exc, n_sync, n_taken, n_ld, n_st, n_br, n_mul, n_div, n_fp, n_ms_insn, n_icbi;
    longint unsigned n_pair, n_demote;
    longint unsigned ms_by [8];    // extra steps by kind of instruction
    longint unsigned n_fast, n_f_ea, n_f_eaw, n_f_cache, n_f_line, n_f_other, n_f_st;
    int bub;            // why the front end was last emptied (a C_E_* value, 0 = no reason pending)
    logic bub_used;
    cause_t why;

    wire st_is_mul = (e_opcd == 6'd7) || (e_opcd == 6'd31 && (e_xo9 == 9'd235 || e_xo9 == 9'd75 || e_xo9 == 9'd11));
    wire st_is_div = (e_opcd == 6'd31) && (e_xo9 == 9'd491 || e_xo9 == 9'd459);
    wire st_is_br  = (e_opcd == 6'd16) || (e_opcd == 6'd18) ||
                     (e_opcd == 6'd19 && (e_xo10 == 10'd16 || e_xo10 == 10'd528));
    wire st_i_wait = (f2_valid && f2_pend && !ibus_rvalid) || (ibus_req && !ibus_gnt);

    always_comb begin
        if (ex_go)                     why = retire ? C_RETIRE : C_MS_STEP;
        else if (e_valid) begin
            if (!e_rdy)                why = C_MS_READ;
            else if (ld_use)           why = C_LD_USE;
            else if (wk_busy || need_walk) why = C_WALK;
            else if (mc_busy)          why = st_is_mul ? C_MUL : st_is_div ? C_DIV : C_FPU;
            else if (!m_free)          why = C_D_RESP;
            else if (mem_need && !dbus_gnt) why = C_D_GNT;
            else                       why = C_EX_OTHER;
        end else begin
            if (wk_busy)               why = C_E_WALK;
            else if (st_i_wait)        why = C_I_WAIT;
            else if (bub != 0)         why = cause_t'(bub);
            else                       why = C_E_OTHER;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            for (int i = 0; i < C_N; i++) cyc[i] <= 0;
            n_misp_bc <= 0; n_misp_ind <= 0; n_exc <= 0; n_sync <= 0; n_taken <= 0;
            n_ld <= 0; n_st <= 0; n_br <= 0; n_mul <= 0; n_div <= 0; n_fp <= 0; n_ms_insn <= 0; n_icbi <= 0;
            bub <= 0; bub_used <= 0; n_pair <= 0; n_demote <= 0;
            for (int i = 0; i < 8; i++) ms_by[i] <= 0;
            n_fast <= 0; n_f_ea <= 0; n_f_eaw <= 0; n_f_st <= 0; n_f_cache <= 0; n_f_line <= 0; n_f_other <= 0;
        end else begin
            cyc[why] <= cyc[why] + 1;
            if (b_go) n_pair <= n_pair + 1;
            if (ex_go && !retire) begin
                if      (e_opcd == 6'd46)                          ms_by[0] <= ms_by[0] + 1;   // lmw
                else if (e_opcd == 6'd47)                          ms_by[1] <= ms_by[1] + 1;   // stmw
                else if (e_opcd == 6'd31 && e_xo10 == 10'd1014)    ms_by[2] <= ms_by[2] + 1;   // dcbz
                else if (e_opcd == 6'd31 && (e_xo10 == 10'd597 || e_xo10 == 10'd533 || e_xo10 == 10'd725 || e_xo10 == 10'd661))
                                                                   ms_by[3] <= ms_by[3] + 1;   // string ops
                else if (e_opcd >= 6'd48 || (e_opcd == 6'd31 && e_xo10[4:0] == 5'd23 && e_xo10[9]))
                                                                   ms_by[4] <= ms_by[4] + 1;   // FP
                else if (ld || st)                                 ms_by[5] <= ms_by[5] + 1;   // other load/store (unaligned)
                else                                               ms_by[6] <= ms_by[6] + 1;
            end
            if (ex_go && ld && !dsi) begin
                if (fast_ok)                       n_fast    <= n_fast + 1;
                else if (pk_ea != ea) begin
                    n_f_ea <= n_f_ea + 1;
                    // would forwarding what was in MEM during the read have been enough?
                    if (fe_a[5:3] == 3'd0 && (e_opcd != 6'd31 || fe_b[5:3] == 3'd0)) n_f_eaw <= n_f_eaw + 1;
                end
                else if (f_store)                  n_f_st    <= n_f_st + 1;
                else if (!pk_ok)                   n_f_cache <= n_f_cache + 1;
                else if (pk_line != d_pa[31:5])    n_f_line  <= n_f_line + 1;
                else                               n_f_other <= n_f_other + 1;
            end
            if (demote) n_demote <= n_demote + 1;
            if (!e_valid && bub != 0) bub_used <= 1;
            if (e_valid && bub_used) begin bub <= 0; bub_used <= 0; end
            if (redirect) begin
                bub_used <= 0;
                if (late_mis)      begin bub <= C_E_MISP; n_misp_bc <= n_misp_bc + 1; end
                else if (dsi || exc) begin bub <= C_E_EXC;  n_exc  <= n_exc + 1; end
                else if (ctx_sync) begin bub <= C_E_SYNC; n_sync <= n_sync + 1; end
                else begin
                    bub <= C_E_MISP;
                    if (e_opcd == 6'd16) n_misp_bc <= n_misp_bc + 1; else n_misp_ind <= n_misp_ind + 1;
                end
            end else if (irefetch) begin bub <= C_E_WALK; bub_used <= 0; end
            else if (adv && id_mis) begin bub <= C_E_TAKEN; bub_used <= 0; n_taken <= n_taken + 1; end
            if (ex_go && retire && !exc && !dsi) begin
                if (ld) n_ld <= n_ld + 1;
                if (st) n_st <= n_st + 1;
                if (st_is_br)  n_br  <= n_br + 1;
                if (st_is_mul) n_mul <= n_mul + 1;
                if (st_is_div) n_div <= n_div + 1;
                if (e_opcd == 6'd59 || e_opcd == 6'd63) n_fp <= n_fp + 1;
                if (e_ms_active) n_ms_insn <= n_ms_insn + 1;
                if (icbi) n_icbi <= n_icbi + 1;
            end
        end
    end

    // +brtrace=<file>: one line per retired branch (pc insn next_pc predicted_pc), and
    // one per ID redirect ("R pc insn"), for sizing predictors offline
    int brf;
    string brname;
    initial begin brf = 0; if ($value$plusargs("brtrace=%s", brname)) brf = $fopen(brname, "w"); end
    always_ff @(posedge clk) if (!rst && brf != 0) begin
        if (ex_go && retire && !exc && !dsi && st_is_br && !e_late) $fwrite(brf, "%h %h %h %h\n", e_pc, e_insn, next_pc, e_pred_pc);
        if (lb_valid) $fwrite(brf, "%h %h %h %h\n", lb_pc, lb_insn, lb_dest, late_mis ? ~lb_dest : lb_dest);
        if (!redirect && !irefetch && adv && id_mis) $fwrite(brf, "R %h %h\n", d_pc, d_insn);
    end

    // why an instruction left ID alone
    longint unsigned np_alone, np_nosecond, np_marker, np_wait, np_cannot, n_swap;
    always_ff @(posedge clk) if (rst) begin
        np_alone <= 0; np_nosecond <= 0; np_marker <= 0; np_wait <= 0; np_cannot <= 0; n_swap <= 0;
    end else begin
        if (b_go && e_swap) n_swap <= n_swap + 1;
        if (adv && !id_wait && d_valid && !two_take) begin
            np_alone <= np_alone + 1;
            if (!d2_valid) np_nosecond <= np_nosecond + 1;
            else if (!q_clean) np_marker <= np_marker + 1;
            else if (q_pair) np_wait <= np_wait + 1;
            else np_cannot <= np_cannot + 1;
        end
    end
    final if ($test$plusargs("pipestats"))
        $display("pipestats: %0d pairs in swapped order; left ID alone %0d: no second insn in queue %0d, fetch marker or solo %0d, pairable but fetch redirected %0d, not pairable %0d",
                 n_swap, np_alone, np_nosecond, np_marker, np_wait, np_cannot);
    final if ($test$plusargs("pipestats")) begin
        longint unsigned tot;
        string names [C_N];
        names[C_RETIRE] = "retire (one or two instructions)";  names[C_MS_STEP] = "extra step of multi-step insn";
        names[C_MS_READ] = "register read for a later step"; names[C_LD_USE] = "load-use stall";
        names[C_WALK] = "page table walk (EX waiting)";     names[C_MUL] = "integer multiply";
        names[C_DIV] = "integer divide";                     names[C_FPU] = "FPU";
        names[C_D_RESP] = "data bus response (D-cache miss / store)"; names[C_D_GNT] = "data bus not granted";
        names[C_EX_OTHER] = "EX waiting, other";             names[C_I_WAIT] = "EX empty: fetch waiting (I-cache miss)";
        names[C_E_MISP] = "EX empty: after mispredicted branch"; names[C_E_EXC] = "EX empty: after exception/interrupt";
        names[C_E_SYNC] = "EX empty: after context-synchronising insn";
        names[C_E_TAKEN] = "EX empty: after ID redirected fetch";
        names[C_E_WALK] = "EX empty: page table walk";       names[C_E_OTHER] = "EX empty: other";
        tot = 0;
        for (int i = 0; i < C_N; i++) tot += cyc[i];
        $display("pipestats: %0d cycles, %0d instructions (%0d as the second of a pair, %0d moved to the first lane)",
                 tot, cyc[C_RETIRE] + n_pair, n_pair, n_demote);
        for (int i = 0; i < C_N; i++)
            $display("pipestats: %6.2f%%  %6.3f cyc/insn  %12d  %s", 100.0 * real'(cyc[i]) / real'(tot),
                     real'(cyc[i]) / real'(cyc[C_RETIRE] + n_pair), cyc[i], names[i]);
        $display("pipestats: extra steps: lmw %0d, stmw %0d, dcbz %0d, string %0d, FP %0d, other load/store %0d, other %0d",
                 ms_by[0], ms_by[1], ms_by[2], ms_by[3], ms_by[4], ms_by[5], ms_by[6]);
        $display("pipestats: loads with an early value %0d; without: base register not ready in ID %0d (%0d of them not from the instruction just ahead), store to the same line just ahead %0d, not in cache or set busy %0d, set holds another page %0d, other %0d",
                 n_fast, n_f_ea, n_f_eaw, n_f_st, n_f_cache, n_f_line, n_f_other);
        $display("pipestats: events: mispredict bc=%0d other=%0d  exceptions=%0d  ctx-sync=%0d (icbi=%0d)  ID-redirects=%0d",
                 n_misp_bc, n_misp_ind, n_exc, n_sync, n_icbi, n_taken);
        $display("pipestats: retired: loads=%0d stores=%0d branches=%0d mul=%0d div=%0d fp=%0d multi-step=%0d",
                 n_ld, n_st, n_br, n_mul, n_div, n_fp, n_ms_insn);
    end
`endif
endmodule
