// Which register-file entries does one step of an instruction read?
//
// A function of the instruction and the multi-step sequencer state only, so
// the pipelined core can evaluate it a cycle early (for the instruction in ID,
// or for the next step of the one in EX) and read the register file before
// the step executes. ppc_exec instantiates it for the step it is executing.
//
// The register file has 128 entries: 0-31 GPRs, 32 a hidden temporary,
// 64-127 the FPRs as halves (64+2n high word, 65+2n low word).

module ppc_ridx (
    input  logic [31:0] insn,
    input  logic        ms_active,
    input  logic [6:0]  ms_reg,
    output logic [6:0]  ra_idx, rb_idx, rs_idx,
    output logic [6:0]  ms_ridx,    // register the sequencer reads this step
    output logic        ms_ruse,    // ms_ridx is really read
    // FP instruction classes (also used by ppc_exec)
    output logic        fp_aform, fp_3op, fp_2op, fp_1op, fp_cmpi, fp_arith
);
    wire [5:0]  opcd  = insn[31:26];
    wire [4:0]  f_rt  = insn[25:21];
    wire [4:0]  f_ra  = insn[20:16];
    wire [4:0]  f_rb  = insn[15:11];
    wire [9:0]  xo10  = insn[10:1];
    wire [4:0]  f_rc5 = insn[10:6];
    wire [4:0]  xo5   = insn[5:1];

    // Multi-step sequencer register selection.
    //   lmw/stmw: the register being moved; string ops: the register holding
    //   byte sk; anything else: the hidden temporary used by page-crossing loads.
    wire is_mw  = (opcd == 6'd46 || opcd == 6'd47);
    wire is_str = (opcd == 6'd31) && (xo10 == 10'd597 || xo10 == 10'd533 || xo10 == 10'd725 || xo10 == 10'd661);
    wire [6:0] sk     = ms_active ? ms_reg : 7'd0;
    wire [4:0] ms_cur = ms_active ? ms_reg[4:0] : f_rt;
    //   FP stores and moves: the source FPR word.
    wire is_fpst = (opcd == 6'd54 || opcd == 6'd55) ||
                   (opcd == 6'd31 && (xo10 == 10'd727 || xo10 == 10'd759));
    wire is_fiw  = (opcd == 6'd31 && xo10 == 10'd983);
    wire is_fpmv = (opcd == 6'd63) && (xo10 == 10'd72 || xo10 == 10'd40 || xo10 == 10'd264 || xo10 == 10'd136);
    wire is_mtfsf = (opcd == 6'd63) && (xo10 == 10'd711);
    // FP arithmetic operand routing. Step numbering (sk):
    //   three operands (fmadd family, fsel): 0 latch frA and frC, 1 compute with frB, 2 write low word
    //   otherwise:                           0 compute,                               1 write low word
    assign fp_aform = (opcd == 6'd59 || opcd == 6'd63) && insn[5];
    assign fp_3op   = fp_aform && (xo5 >= 5'd28 || (xo5 == 5'd23 && opcd == 6'd63));
    assign fp_2op   = fp_aform && (xo5 == 5'd18 || xo5 == 5'd20 || xo5 == 5'd21 || xo5 == 5'd25);
    assign fp_1op   = (opcd == 6'd63) && !insn[5] && (xo10 == 10'd12 || xo10 == 10'd14 || xo10 == 10'd15);
    assign fp_cmpi  = (opcd == 6'd63) && !insn[5] && (xo10 == 10'd0 || xo10 == 10'd32);
    assign fp_arith = fp_3op | fp_2op | fp_1op | fp_cmpi;
    wire is_stfs  = (opcd == 6'd52 || opcd == 6'd53) ||
                    (opcd == 6'd31 && (xo10 == 10'd663 || xo10 == 10'd695));
    wire [4:0] fp_breg = ((fp_3op && sk[1:0] == 2'd0) || (fp_2op && xo5 == 5'd25)) ? f_rc5 : f_rb;

    assign ra_idx = fp_arith ? {1'b1, f_ra, 1'b0} : {2'b0, f_ra};
    assign rs_idx = fp_arith ? {1'b1, f_ra, 1'b1} : is_stfs ? {1'b1, f_rt, 1'b0} : {2'b0, f_rt};
    assign rb_idx = fp_arith ? {1'b1, fp_breg, 1'b0} : {2'b0, f_rb};

    assign ms_ridx = fp_arith ? {1'b1, fp_breg, 1'b1} :
                     is_stfs  ? {1'b1, f_rt, 1'b1} :
                     is_mw    ? {2'b0, ms_cur} :
                     is_str   ? {2'b0, f_rt + sk[6:2]} :
                     is_fpst  ? {1'b1, f_rt, sk[0]} :
                     is_fiw   ? {1'b1, f_rt, 1'b1} :
                     is_fpmv  ? {1'b1, f_rb, sk[0]} :
                     is_mtfsf ? {1'b1, f_rb, 1'b1} : 7'd32;
    assign ms_ruse = ms_active | is_mw | is_str | is_fpst | is_fiw | is_fpmv | is_mtfsf | fp_arith | is_stfs;
endmodule
