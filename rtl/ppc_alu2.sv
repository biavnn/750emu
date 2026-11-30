// Second execution lane of the pipeline: the simple integer instructions.
//
// The pipeline can execute two instructions in one cycle when the younger one
// is from the set below and does not depend on the older one (see ppc_pair).
// This module is that younger instruction's whole execution: no memory access,
// no exception, no special register other than CR and XER[CA], one cycle.
//
// Its results must equal what ppc_exec computes for the same instruction; the
// lockstep tests compare every step the pipeline retires against the
// reference core, which uses ppc_exec alone.
//
//   addi addis addic addic. subfic  ori oris xori xoris andi. andis.
//   rlwinm rlwimi rlwnm  cmpi cmpli cmp cmpl
//   add addc adde addze addme subf subfc subfe subfze subfme neg   (OE = 0)
//   and andc or nor xor nand eqv orc slw srw sraw srawi cntlzw extsb extsh
//
// `ok` says whether insn is in the set; the other outputs describe what it
// reads and writes, as functions of the instruction alone, for ppc_pair.

module ppc_alu2 (
    input  logic [31:0] insn,
    input  logic [31:0] va, vb, vs,     // GPR[RA], GPR[RB], GPR[RS]
    input  logic        xer_so, xer_ca,
    // decode (instruction only)
    output logic        ok,
    output logic        rd_ra, rd_rb, rd_rs, rd_ca,   // what it reads
    output logic        wr_en,          // writes a GPR
    output logic [4:0]  wr_idx,
    output logic        cr_we,          // writes one CR field (and reads XER[SO] for it)
    output logic [2:0]  cr_fld,         //   IBM field number, 0 = CR0
    output logic        ca_we,          // writes XER[CA]
    // execute
    output logic [31:0] wr_val,
    output logic [3:0]  cr_val,
    output logic        ca
);
    wire [5:0]  opcd = insn[31:26];
    wire [4:0]  f_rt = insn[25:21];
    wire [4:0]  f_ra = insn[20:16];
    wire [4:0]  f_rb = insn[15:11];
    wire [9:0]  xo10 = insn[10:1];
    wire        f_rc = insn[0];
    wire [31:0] simm = {{16{insn[15]}}, insn[15:0]};
    wire [31:0] uimm = {16'b0, insn[15:0]};
    wire [31:0] shim = {insn[15:0], 16'd0};
    wire [31:0] va0  = (f_ra == 5'd0) ? 32'd0 : va;

    function automatic logic [31:0] rotl32(input logic [31:0] x, input logic [4:0] n);
        rotl32 = (x << n) | (x >> (6'd32 - {1'b0, n}));
    endfunction
    function automatic logic [31:0] ppc_mask(input logic [4:0] mb, input logic [4:0] me);
        logic [31:0] m1, m2;
        m1 = 32'hFFFF_FFFF >> mb;
        m2 = 32'hFFFF_FFFF << (5'd31 - me);
        ppc_mask = (mb <= me) ? (m1 & m2) : (m1 | m2);
    endfunction
    function automatic logic [31:0] clz32(input logic [31:0] x);
        clz32 = 32'd32;
        for (int i = 0; i < 32; i++)
            if (x[i]) clz32 = 32'(31 - i);
    endfunction

    // ---- decode ----
    typedef enum logic [3:0] { K_NONE, K_ADDI, K_ADDIS, K_ADD, K_CMP, K_LOGI, K_ROT, K_LOG } kind_t;
    kind_t kind;
    logic  rec, cmp_signed, cmp_imm;
    always_comb begin
        kind = K_NONE; rec = 1'b0; cmp_signed = 1'b0; cmp_imm = 1'b0;
        rd_ra = 1'b0; rd_rb = 1'b0; rd_rs = 1'b0; rd_ca = 1'b0;
        wr_en = 1'b0; wr_idx = f_rt; ca_we = 1'b0;
        case (opcd)
            6'd14: begin kind = K_ADDI;  rd_ra = (f_ra != 5'd0); wr_en = 1'b1; end
            6'd15: begin kind = K_ADDIS; rd_ra = (f_ra != 5'd0); wr_en = 1'b1; end
            6'd12, 6'd13, 6'd8: begin kind = K_ADD; rd_ra = 1'b1; wr_en = 1'b1; ca_we = 1'b1; rec = (opcd == 6'd13); end
            6'd11: begin kind = K_CMP; rd_ra = 1'b1; cmp_signed = 1'b1; cmp_imm = 1'b1; end
            6'd10: begin kind = K_CMP; rd_ra = 1'b1; cmp_imm = 1'b1; end
            6'd24, 6'd25, 6'd26, 6'd27, 6'd28, 6'd29: begin
                kind = K_LOGI; rd_rs = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = (opcd == 6'd28 || opcd == 6'd29);
            end
            6'd21: begin kind = K_ROT; rd_rs = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; end
            6'd20: begin kind = K_ROT; rd_rs = 1'b1; rd_ra = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; end
            6'd23: begin kind = K_ROT; rd_rs = 1'b1; rd_rb = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; end
            6'd31: case (xo10)
                10'd266, 10'd40: begin kind = K_ADD; rd_ra = 1'b1; rd_rb = 1'b1; wr_en = 1'b1; rec = f_rc; end   // add, subf
                10'd10, 10'd8:   begin kind = K_ADD; rd_ra = 1'b1; rd_rb = 1'b1; wr_en = 1'b1; rec = f_rc; ca_we = 1'b1; end   // addc, subfc
                10'd138, 10'd136: begin kind = K_ADD; rd_ra = 1'b1; rd_rb = 1'b1; rd_ca = 1'b1; wr_en = 1'b1; rec = f_rc; ca_we = 1'b1; end   // adde, subfe
                10'd234, 10'd202, 10'd232, 10'd200: begin                                                          // addme, addze, subfme, subfze
                    kind = K_ADD; rd_ra = 1'b1; rd_ca = 1'b1; wr_en = 1'b1; rec = f_rc; ca_we = 1'b1; end
                10'd104: begin kind = K_ADD; rd_ra = 1'b1; wr_en = 1'b1; rec = f_rc; end                           // neg
                10'd0:   begin kind = K_CMP; rd_ra = 1'b1; rd_rb = 1'b1; cmp_signed = 1'b1; end                    // cmp
                10'd32:  begin kind = K_CMP; rd_ra = 1'b1; rd_rb = 1'b1; end                                       // cmpl
                10'd28, 10'd60, 10'd444, 10'd124, 10'd316, 10'd476, 10'd284, 10'd412, 10'd24, 10'd536: begin
                    kind = K_LOG; rd_rs = 1'b1; rd_rb = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; end
                10'd792: begin kind = K_LOG; rd_rs = 1'b1; rd_rb = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; ca_we = 1'b1; end   // sraw
                10'd824: begin kind = K_LOG; rd_rs = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; ca_we = 1'b1; end                 // srawi
                10'd26, 10'd954, 10'd922: begin kind = K_LOG; rd_rs = 1'b1; wr_en = 1'b1; wr_idx = f_ra; rec = f_rc; end              // cntlzw, extsb, extsh
                default: ;
            endcase
            default: ;
        endcase
    end
    assign ok     = (kind != K_NONE);
    assign cr_we  = (kind == K_CMP) || rec;
    assign cr_fld = (kind == K_CMP) ? insn[25:23] : 3'd0;

    // ---- adder (same operand selection as ppc_exec) ----
    logic [31:0] add_a, add_b;
    logic        add_cin;
    always_comb begin
        add_a = va; add_b = vb; add_cin = 1'b0;
        case (opcd)
            6'd12, 6'd13: add_b = simm;
            6'd8:  begin add_a = ~va; add_b = simm; add_cin = 1'b1; end
            default: case (xo10)
                10'd138: add_cin = xer_ca;
                10'd234: begin add_b = 32'hFFFF_FFFF; add_cin = xer_ca; end
                10'd202: begin add_b = 32'd0;         add_cin = xer_ca; end
                10'd40, 10'd8: begin add_a = ~va; add_cin = 1'b1; end
                10'd136: begin add_a = ~va; add_cin = xer_ca; end
                10'd232: begin add_a = ~va; add_b = 32'hFFFF_FFFF; add_cin = xer_ca; end
                10'd200: begin add_a = ~va; add_b = 32'd0; add_cin = xer_ca; end
                10'd104: begin add_a = ~va; add_b = 32'd0; add_cin = 1'b1; end
                default: ;
            endcase
        endcase
    end
    wire [32:0] add_full = {1'b0, add_a} + {1'b0, add_b} + {32'd0, add_cin};

    // ---- shifts ----
    wire [5:0]  shn     = vb[5:0];
    wire [4:0]  sraw_n  = shn[5] ? 5'd31 : shn[4:0];
    wire        sraw_ca = vs[31] & (shn[5] | (|(vs & ~(32'hFFFF_FFFF << shn[4:0]))));
    wire        srawi_ca = vs[31] & (|(vs & ~(32'hFFFF_FFFF << f_rb)));
    wire [31:0] rmask   = ppc_mask(insn[10:6], insn[5:1]);

    // ---- compare ----
    wire [31:0] cmp_b = !cmp_imm ? vb : cmp_signed ? simm : uimm;
    wire        cmp_lt = cmp_signed ? ($signed(va) < $signed(cmp_b)) : (va < cmp_b);
    wire        cmp_gt = cmp_signed ? ($signed(va) > $signed(cmp_b)) : (va > cmp_b);

    always_comb begin
        wr_val = 32'd0; ca = add_full[32];
        case (kind)
            K_ADDI:  wr_val = va0 + simm;
            K_ADDIS: wr_val = va0 + shim;
            K_ADD:   wr_val = add_full[31:0];
            K_LOGI: case (opcd)
                6'd24: wr_val = vs | uimm;
                6'd25: wr_val = vs | shim;
                6'd26: wr_val = vs ^ uimm;
                6'd27: wr_val = vs ^ shim;
                6'd28: wr_val = vs & uimm;
                default: wr_val = vs & shim;
            endcase
            K_ROT: case (opcd)
                6'd21: wr_val = rotl32(vs, f_rb) & rmask;
                6'd23: wr_val = rotl32(vs, vb[4:0]) & rmask;
                default: wr_val = (rotl32(vs, f_rb) & rmask) | (va & ~rmask);
            endcase
            K_LOG: case (xo10)
                10'd28:  wr_val = vs & vb;
                10'd60:  wr_val = vs & ~vb;
                10'd444: wr_val = vs | vb;
                10'd124: wr_val = ~(vs | vb);
                10'd316: wr_val = vs ^ vb;
                10'd476: wr_val = ~(vs & vb);
                10'd284: wr_val = ~(vs ^ vb);
                10'd412: wr_val = vs | ~vb;
                10'd24:  wr_val = shn[5] ? 32'd0 : (vs << shn[4:0]);
                10'd536: wr_val = shn[5] ? 32'd0 : (vs >> shn[4:0]);
                10'd792: begin wr_val = 32'($signed(vs) >>> sraw_n); ca = sraw_ca; end
                10'd824: begin wr_val = 32'($signed(vs) >>> f_rb);   ca = srawi_ca; end
                10'd26:  wr_val = clz32(vs);
                10'd954: wr_val = {{24{vs[7]}},  vs[7:0]};
                default: wr_val = {{16{vs[15]}}, vs[15:0]};
            endcase
            default: ;
        endcase
        cr_val = (kind == K_CMP) ? {cmp_lt, cmp_gt, va == cmp_b, xer_so}
                                 : {wr_val[31], ~wr_val[31] & (|wr_val), wr_val == 32'd0, xer_so};
    end
endmodule
