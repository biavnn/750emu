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
    parameter logic [31:0] PVR      = 32'h0008_0301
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
    // Two results can be written in one cycle (a load with update writes the
    // loaded value and the new base), but RAM has one write port. So there are
    // two banks, each with its own write port: gpr for the main result, gpr_up
    // (GPRs only) for the base update, and one flip-flop per GPR recording
    // which bank holds its current value.
    (* ram_style = "distributed" *) logic [31:0] gpr [128];
    (* ram_style = "distributed" *) logic [31:0] gpr_up [32];
    logic [31:0] gpr_in_up;
    initial for (int i = 0; i < 32; i++) gpr_up[i] = 32'd0;
    function automatic logic [31:0] rf_read(input logic [6:0] idx);
        rf_read = (idx[6:5] == 2'b00 && gpr_in_up[idx[4:0]]) ? gpr_up[idx[4:0]] : gpr[idx];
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

    // F2: one fetch in flight or waiting for ID
    logic        f2_valid;
    logic        f2_pend;                                         //   response not received yet
    logic        f2_have;                                         //   response held in f2_insn
    logic        f2_kill;                                         //   wrong path: drop the response
    logic        f2_imiss, f2_iflt;
    logic [31:0] f2_pc, f2_insn, f2_ifbits;
    logic [31:0] f2_npc, d_npc;                                   // where fetch went after this instruction

    logic        d_valid;  logic [31:0] d_pc, d_insn;            // F2/ID
    logic        d_imiss, d_iflt; logic [31:0] d_ifbits;          //   fetch marker
    logic        e_valid;  logic [31:0] e_pc, e_insn;            // ID/EX
    logic        e_imiss, e_iflt; logic [31:0] e_ifbits;
    logic        e_nf_i, e_nf_d;                                  // walker found no PTE
    logic [31:0] e_pred_pc;                                       // predicted next PC
    logic        e_bp_cond, e_bp_pred, e_bp_bias;                 // conditional bc: predicted taken, static bias
    logic        e_ms_active; logic [6:0] e_ms_reg;               // multi-step sequencer
    logic        resv;        logic [31:0] resv_addr;             // lwarx reservation

    typedef struct packed {
        logic        valid;
        logic [31:0] pc, insn;
        logic        rf_we, ld;  logic [6:0] rf_idx; logic [31:0] rf_val;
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
    localparam int BTB_BITS = 12;                 // 4096 targets (block RAM)
    localparam int BTB_TAGW = 8;
    localparam int BTB_TGTW = 20;                 // target bits [21:2]; the rest come from the PC
    localparam int BTB_W    = 3 + BTB_TAGW + BTB_TGTW;   // {valid, return, tag, target, strong}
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
    wire        btb_cur = btb_ra == pc_f[2 +: BTB_BITS];
    // After a redirect from EX there was no time to read the block RAM for the
    // new PC, so a small copy of the most recent entries (LUT RAM, read in
    // the same cycle) stands in for that one fetch.
    localparam int BTS_BITS = 6;
    (* ram_style = "distributed" *) logic [BTB_W + BTB_BITS - BTS_BITS - 1:0] bts [1 << BTS_BITS];
    initial for (int i = 0; i < (1 << BTS_BITS); i++) bts[i] = '0;
    wire [BTB_W + BTB_BITS - BTS_BITS - 1:0] bts_q = bts[pc_f[2 +: BTS_BITS]];
    wire        bts_ok  = bts_q[BTB_W +: BTB_BITS - BTS_BITS] == pc_f[2 + BTS_BITS +: BTB_BITS - BTS_BITS];
    wire [BTB_W-1:0] btb_e = btb_cur ? btb_q : bts_q[BTB_W-1:0];
    wire        btb_hit = btb_e[BTB_W-1] && (btb_cur || bts_ok) &&
                          btb_e[BTB_TGTW + 1 +: BTB_TAGW] == pc_f[2 + BTB_BITS +: BTB_TAGW];
    wire [31:0] f_npc   = !btb_hit ? pc_f + 32'd4 : btb_e[BTB_W-2] ? ras_top
                                   : {pc_f[31:BTB_TGTW+2], btb_e[BTB_TGTW:1], 2'b00};

    logic                f2_bhit, f2_bstr, d_bhit, d_bstr;   // target buffer entry used for this fetch
    logic [1:0]          d_bht;                   // counter read for the instruction in ID
    logic [BHT_BITS-1:0] d_bidx, e_bidx;          //   and where it came from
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

    //
    // Whether a read index equals the register MEM or WB is writing is also
    // worked out the cycle before (fe_*: {MEM result, MEM base update, WB
    // result, WB base update}), from the values the pipeline registers are
    // about to take, so forwarding in EX is a select on registered bits.
    logic [3:0]  fe_a, fe_b, fe_s, fe_m;

    function automatic logic [31:0] fwd(input logic [3:0] fe, input logic [31:0] pre);
        if      (m.valid && m.rf_we && !m.ld && fe[3]) fwd = m.rf_val;
        else if (m.valid && m.up_we && fe[2])          fwd = m.up_val;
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

    // Which GPR fields does the EX instruction actually read? (for load-use stalls)
    logic uses_ra, uses_rb, uses_rs;
    always_comb begin
        uses_ra = 1'b1; uses_rb = 1'b0; uses_rs = 1'b1;
        case (e_opcd)
            6'd16, 6'd18, 6'd19: begin uses_ra = 0; uses_rs = 0; end               // branches, CR ops
            6'd14, 6'd15, 6'd12, 6'd13, 6'd8, 6'd7, 6'd11, 6'd10,                  // D-form arith/cmp
            6'd32, 6'd33, 6'd34, 6'd35, 6'd40, 6'd41, 6'd42, 6'd43,                // D-form loads
            6'd46, 6'd47: uses_rs = 0;                                             // lmw / stmw (stmw uses ms_cur)
            6'd23: uses_rb = 1;                                                    // rlwnm
            6'd59, 6'd63: uses_rb = 1;                                             // FP: all ports may be read
            6'd31: begin
                uses_rb = 1;
                case (e_xo9)
                    9'd266, 9'd10, 9'd138, 9'd234, 9'd202, 9'd40, 9'd8, 9'd136, 9'd232,
                    9'd200, 9'd104, 9'd235, 9'd75, 9'd11, 9'd491, 9'd459: uses_rs = 0;
                    default: case (e_xo10)
                        10'd0, 10'd32, 10'd19, 10'd83, 10'd339, 10'd371, 10'd512,
                        10'd23, 10'd55, 10'd87, 10'd119, 10'd279, 10'd311, 10'd343, 10'd375,
                        10'd534, 10'd790: uses_rs = 0;
                        default: ;
                    endcase
                endcase
            end
            default: ;
        endcase
    end

    wire ld_use = e_valid && m.valid && m.ld &&
                  ((uses_ra && fe_a[3]) || (uses_rb && fe_b[3]) ||
                   (uses_rs && fe_s[3]) || (ms_ruse && fe_m[3]));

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

    ppc_exec #(.PVR(PVR)) u_exec (
        .clk, .rst, .ex_en(base_go), .step(ex_go), .busy(mc_busy),
        .insn(e_insn), .pc(e_pc),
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
    assign base_go = e_valid && e_rdy && !ld_use;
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
    wire ms_cont   = ex_commit && ms_active_n;                    // multi-step instruction continues
    wire redirect  = ex_go && (dsi || exc || ctx_sync || (retire && next_pc != e_pred_pc));
    wire [31:0] redirect_pc = dsi ? ppc_pkg::exc_vector(msr, 20'h00300) : next_pc;
    wire irefetch  = wk_done && !wk_nf && e_iwalk;                // page now in the ITLB: fetch again
    wire hold      = e_valid && (!ex_go || ms_cont);              // EX keeps its instruction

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
    wire f2_take    = adv && !id_wait && !id_mis && f2_ready;                // F2 moves to ID
    wire [31:0] f2_insn_now = (f2_imiss | f2_iflt) ? 32'd0 : f2_have ? f2_insn : ibus_rdata;
    wire f1_can     = !kill_front && (!f2_valid || f2_take);
    assign ibus_req  = f1_can && i_ok;
    assign ibus_addr = i_pa;
    wire f1_go      = f1_can && (!i_ok || ibus_gnt);              // fetch issued, or marker created

    wire [31:0] d_fbits_x = d_flt ? d_fbits : 32'h4000_0000;

    ppc_mmu u_mmu (
        .clk, .rst, .msr,
        .i_ea(pc_f), .i_pa, .i_ok, .i_miss, .i_flt, .i_fbits,
        .d_ea(ea), .d_store(st), .d_pa, .d_ok, .d_miss, .d_flt, .d_fbits,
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
    wire btb_we = !rst && adv && !id_wait && (id_mis || btb_firm);
    wire [BTB_W-1:0] btb_wd = {id_taken | (id_mis & btb_keep), id_ret, d_pc[2 + BTB_BITS +: BTB_TAGW],
                               id_target[2 +: BTB_TGTW], !id_mis};
    always_ff @(posedge clk)
        if (btb_we) btb[d_pc[2 +: BTB_BITS]] <= btb_wd;
    always_ff @(posedge clk)
        if (btb_we) bts[d_pc[2 +: BTS_BITS]] <= {d_pc[2 + BTS_BITS +: BTB_BITS - BTS_BITS], btb_wd};
    // read for the PC that F1 holds next: ID's target when ID redirects fetch,
    // otherwise the next sequential/predicted PC. (After a redirect from EX the
    // first fetch goes unpredicted: btb_ra will not match.)
    wire                 btb_en = f1_go || id_mis;
    wire [BTB_BITS-1:0]  btb_rx = id_mis ? id_npc[2 +: BTB_BITS] : f_npc[2 +: BTB_BITS];
    always_ff @(posedge clk) if (btb_en) btb_m <= btb[btb_rx];
    always_ff @(posedge clk) if (btb_en) begin btb_byp <= btb_we && d_pc[2 +: BTB_BITS] == btb_rx; btb_bd <= btb_wd; end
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
    wire [BHT_BITS-1:0] f2_bidx = f2_pc[2 +: BHT_BITS] ^ {ghist_n, {(BHT_BITS-BHT_HIST){1'b0}}};

    // Register file write ports. If both write the same register the main
    // result wins.
    wire rf_main_we = !rst && w.valid && w.rf_we;
    wire rf_up_we   = !rst && w.valid && w.up_we && !(w.rf_we && w.rf_idx == {2'b0, w.up_idx});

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
        if      (rf_main_we && w.rf_idx == idx)        rf_next = w.rf_val;
        else if (rf_up_we && {2'b0, w.up_idx} == idx)  rf_next = w.up_val;
        else                                           rf_next = cur;
    endfunction
    // forwarding matches for idx next cycle: MEM takes EX's destinations if it
    // is free (else keeps its own), WB takes MEM's
    logic [6:0] wa_idx_w;
    assign wa_idx_w = wa_idx;
    function automatic logic [3:0] fe_next(input logic [6:0] idx);
        fe_next[3] = m_free ? (wa_idx_w == idx)      : (m.rf_idx == idx);
        fe_next[2] = m_free ? ({2'b0, e_ra} == idx)  : ({2'b0, m.up_idx} == idx);
        fe_next[1] = (m.rf_idx == idx);
        fe_next[0] = ({2'b0, m.up_idx} == idx);
    endfunction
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

    always_ff @(posedge clk) begin
        if (rst) begin
            pc_f <= RESET_PC;
            f2_valid <= 0; f2_pend <= 0; f2_have <= 0; f2_kill <= 0; f2_imiss <= 0; f2_iflt <= 0;
            f2_pc <= 0; f2_insn <= 0; f2_ifbits <= 0; f2_npc <= 0; d_npc <= 0;
            e_bp_cond <= 0; e_bp_pred <= 0; e_bp_bias <= 0; bu_valid <= 0; bu_idx <= 0; bu_agree <= 0;
            ghist <= 0; ras_sp <= 0; f2_bhit <= 0; f2_bstr <= 0; d_bhit <= 0; d_bstr <= 0; d_bht <= 2'b10; d_bidx <= 0; e_bidx <= 0;
            d_valid <= 0; d_pc <= 0; d_insn <= 0; d_imiss <= 0; d_iflt <= 0; d_ifbits <= 0;
            e_valid <= 0; e_pc <= 0; e_insn <= 0; e_pred_pc <= 0;
            e_imiss <= 0; e_iflt <= 0; e_ifbits <= 0; e_nf_i <= 0; e_nf_d <= 0;
            e_ms_active <= 0; e_ms_reg <= 0;
            m <= '0; w <= '0; gpr_in_up <= '0;
            e_ra_idx <= 0; e_rb_idx <= 0; e_rs_idx <= 0; e_ms_idx <= 0; e_rdy <= 1;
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
                if (w.rf_we && w.rf_idx[6:5] == 2'b00) gpr_in_up[w.rf_idx[4:0]] <= 1'b0;
                if (rf_up_we) gpr_in_up[w.up_idx] <= 1'b1;
                if (w.retire && !w.exc) instret <= instret + 64'd1;
            end

            // ---- MEM -> WB ----
            w <= m;
            w.valid <= m.valid && m_done;
            if (m.ld) w.rf_val <= m_ld_val;

            // ---- EX -> MEM ----
            if (m_free) begin
                m.valid   <= ex_go;
                m.pc      <= e_pc;       m.insn   <= e_insn;
                m.rf_we   <= (wa_en | ld) & ~dsi;   m.ld <= ld & ~dsi;
                m.rf_idx  <= wa_idx;     m.rf_val <= wa_val;
                m.up_we   <= wb_en & ~dsi;  m.up_idx <= e_ra;    m.up_val <= wb_val;
                m.st      <= st & ~dsi;  m.ea     <= ea;      m.pa <= d_pa;  m.st_data <= st_data;
                m.size    <= msize;      m.sext   <= ld_sext; m.brev    <= ld_brev;
                m.mrg     <= ld_mrg;     m.pos    <= ld_pos;  m.acc     <= ld_acc;   m.fsize <= fsize;   m.s2d <= ld_s2d;
                m.retire  <= retire;
                m.cr  <= dsi ? cr  : cr_n;   m.xer <= dsi ? xer : xer_n;
                m.lr  <= dsi ? lr  : lr_n;   m.ctr <= dsi ? ctr : ctr_n;
                m.msr <= dsi ? ppc_pkg::exc_msr(msr) : msr_n;
                m.exc <= exc | dsi;
            end

            if (wk_done && wk_nf) begin
                if (e_iwalk) e_nf_i <= 1; else e_nf_d <= 1;
            end
            if (ex_go) begin
                e_nf_i <= 0; e_nf_d <= 0;
                tb <= tb + 64'd1;
                dec_r <= dec_n;
                if (int_ack_dec) dec_pend <= 0;
                if (!dec_r[31] && dec_n[31]) dec_pend <= 1;
            end
            if (dsi) begin
                srr0 <= e_pc;
                srr1 <= ppc_pkg::exc_srr1(msr);
                msr  <= ppc_pkg::exc_msr(msr);
                e_ms_active <= 0; e_ms_reg <= 0;
            end else if (ex_commit) begin
                cr <= cr_n; xer <= xer_n; lr <= lr_n; ctr <= ctr_n; msr <= msr_n; fpscr <= fpscr_n;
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

            // ---- early register file read for the step in EX next cycle ----
            if (!e_rdy) begin                                 // read cycle of a later step
                pre_a <= rd_a; pre_b <= rd_b; pre_s <= rd_s; pre_m <= rd_m;
                fe_a <= fe_next(e_ra_idx); fe_b <= fe_next(e_rb_idx); fe_s <= fe_next(e_rs_idx); fe_m <= fe_next(e_ms_idx);
                e_rdy <= 1;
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

            // ---- branch counter update request (applied next cycle) ----
            bu_valid <= ex_go && retire && !exc && !dsi && e_bp_cond;
            bu_idx   <= e_bidx;
            bu_agree <= ((e_bp_pred ^ (next_pc != e_pred_pc)) == e_bp_bias);   // actual direction vs the static rule
            if (ex_go && retire && !exc && !dsi && e_bp_cond && next_pc != e_pred_pc) ghist[0] <= ~ghist[0];

            // ---- front end ----
            if (f2_resp) begin
                f2_pend <= 0;
                if (f2_kill) f2_valid <= 0;
                else begin f2_have <= 1; f2_insn <= ibus_rdata; end
            end
            if (kill_front) begin
                if (f2_valid && f2_pend && !ibus_rvalid) f2_kill <= 1;    // response still to come
                else f2_valid <= 0;
            end
            if (redirect || irefetch) begin
                pc_f <= redirect ? redirect_pc : e_pc;
                d_valid <= 0; e_valid <= 0;
            end else if (adv && id_wait) begin
                e_valid <= 0;                                 // a bubble; the bctr stays in ID
            end else if (adv) begin
                ghist <= ghist_n;
                if (d_valid && id_taken && id_ret) ras_sp <= ras_sp - 1'b1;
                if (d_valid && id_call) begin ras[ras_sp + 1'b1] <= d_pc[31:2] + 30'd1; ras_sp <= ras_sp + 1'b1; end
                e_bidx <= d_bidx;
                e_valid <= d_valid; e_pc <= d_pc; e_insn <= d_insn;
                e_imiss <= d_imiss; e_iflt <= d_iflt; e_ifbits <= d_ifbits;
                e_pred_pc <= id_npc;
                e_bp_cond <= d_cond; e_bp_pred <= d_bcpred; e_bp_bias <= d_bias;
                if (id_mis) begin
                    pc_f <= id_npc;
                    d_valid <= 0;
                end else if (f2_ready) begin
                    d_valid <= 1; d_pc <= f2_pc; d_npc <= f2_npc; d_insn <= f2_insn_now;
                    d_imiss <= f2_imiss; d_iflt <= f2_iflt; d_ifbits <= f2_ifbits;
                    d_bht <= bht[f2_bidx]; d_bidx <= f2_bidx; d_bhit <= f2_bhit; d_bstr <= f2_bstr;
                    f2_valid <= 0;
                end else begin
                    d_valid <= 0;
                end
            end
            if (f1_go) begin
                // a fetch that cannot be translated yet becomes a marker (no bus request)
                f2_valid <= 1; f2_pc <= pc_f; f2_npc <= f_npc; f2_bhit <= btb_hit; f2_bstr <= btb_e[0]; f2_pend <= i_ok; f2_have <= 0; f2_kill <= 0;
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
    function automatic logic [3:0] fe_now(input logic [6:0] idx);
        fe_now = {m.rf_idx == idx, {2'b0, m.up_idx} == idx, w.rf_idx == idx, {2'b0, w.up_idx} == idx};
    endfunction
    always_ff @(posedge clk)
        if (!rst && e_valid && e_rdy &&
            (fe_a != fe_now(e_ra_idx) || fe_b != fe_now(e_rb_idx) || fe_s != fe_now(e_rs_idx) || fe_m != fe_now(e_ms_idx)))
            $fatal(1, "ppc_pipe: registered forwarding match is wrong at pc %h", e_pc);

    typedef enum int {
        C_RETIRE, C_MS_STEP, C_MS_READ, C_LD_USE, C_WALK, C_MUL, C_DIV, C_FPU, C_D_RESP, C_D_GNT, C_EX_OTHER,
        C_I_WAIT, C_E_MISP, C_E_EXC, C_E_SYNC, C_E_TAKEN, C_E_WALK, C_E_OTHER, C_N
    } cause_t;
    longint unsigned cyc [C_N];
    longint unsigned n_misp_bc, n_misp_ind, n_exc, n_sync, n_taken, n_ld, n_st, n_br, n_mul, n_div, n_fp, n_ms_insn, n_icbi;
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
            bub <= 0; bub_used <= 0;
        end else begin
            cyc[why] <= cyc[why] + 1;
            if (!e_valid && bub != 0) bub_used <= 1;
            if (e_valid && bub_used) begin bub <= 0; bub_used <= 0; end
            if (redirect) begin
                bub_used <= 0;
                if (dsi || exc)    begin bub <= C_E_EXC;  n_exc  <= n_exc + 1; end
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
        if (ex_go && retire && !exc && !dsi && st_is_br) $fwrite(brf, "%h %h %h %h\n", e_pc, e_insn, next_pc, e_pred_pc);
        if (!redirect && !irefetch && adv && id_mis) $fwrite(brf, "R %h %h\n", d_pc, d_insn);
    end

    final if ($test$plusargs("pipestats")) begin
        longint unsigned tot;
        string names [C_N];
        names[C_RETIRE] = "retire (one per instruction)";  names[C_MS_STEP] = "extra step of multi-step insn";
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
        $display("pipestats: %0d cycles, %0d instructions", tot, cyc[C_RETIRE]);
        for (int i = 0; i < C_N; i++)
            $display("pipestats: %6.2f%%  %6.3f cyc/insn  %12d  %s", 100.0 * real'(cyc[i]) / real'(tot),
                     real'(cyc[i]) / real'(cyc[C_RETIRE]), cyc[i], names[i]);
        $display("pipestats: events: mispredict bc=%0d other=%0d  exceptions=%0d  ctx-sync=%0d (icbi=%0d)  ID-redirects=%0d",
                 n_misp_bc, n_misp_ind, n_exc, n_sync, n_icbi, n_taken);
        $display("pipestats: retired: loads=%0d stores=%0d branches=%0d mul=%0d div=%0d fp=%0d multi-step=%0d",
                 n_ld, n_st, n_br, n_mul, n_div, n_fp, n_ms_insn);
    end
`endif
endmodule
