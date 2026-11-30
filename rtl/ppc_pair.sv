// Can the first two instructions in the fetch queue (Q0, then Q1) execute in
// the same cycle?
//
// The pipeline has one full execution unit (ppc_exec) and one for simple
// integer instructions (ppc_alu2, "simple" below). Two orders are possible:
//
//   pair   Q0 in ppc_exec, Q1 simple. Q1 executes in the cycle Q0 completes.
//   swap   Q0 simple, Q1 in ppc_exec. Q0's result is committed in the cycle
//          Q1 executes its first step. Q1 does not see Q0's condition
//          register result in that cycle, so if Q0 writes the CR, Q1 must
//          not touch it, with one exception: a conditional branch (bc). It
//          goes ahead as predicted and is checked the cycle after, against
//          the CR as Q0 left it (`late`), so a compare and its branch still
//          share a cycle.
//
// Either is only right if the result is what executing them one after the
// other would give:
//   - the instruction in ppc_exec is one whose effects are fully described
//     here (what it writes to the GPRs and to XER[CA]/XER[SO]). Instructions
//     that change the interrupt or translation state, write several
//     registers over several steps, or use the FPU are left out, as is
//     anything unknown;
//   - the younger one reads no GPR the older one writes;
//   - pair: Q1 reads no XER bit that Q0 writes;
//   - swap: Q0 does not write XER[CA], Q1 does not write the GPR Q0 writes
//     (the two results would have to be ordered), and Q1 does not read the
//     time base or decrementer (it would see them one step early).
// Everything else that could separate the two (exceptions, interrupts,
// mispredictions, the decrementer expiring between them) is handled when they
// execute, in ppc_pipe.
//
// This must err on the side of "no": a wrong "yes" is a wrong result.
//
// The decision is split in two so that little of it is left for the cycle in
// which it is needed: ppc_pclass describes one instruction (done as it enters
// the fetch queue), ppc_pair compares two descriptions.


module ppc_pclass (
    input  logic [31:0] insn,
    // simple-instruction decode, from ppc_alu2
    input  logic        s_ok, s_wr_en, s_ca_we, s_cr_we, s_rd_ra, s_rd_rb, s_rd_rs, s_rd_ca,
    input  logic [4:0]  s_wr_idx,
    output ppc_pkg::pclass_t k
);
    typedef struct packed {
        logic ok, swap_ok, w_rt, w_ra, w_ca, w_so, cr_touch;
    } cplx_t;

    function automatic cplx_t cplx(input logic [31:0] insn);
        logic [5:0] opcd; logic [9:0] xo10; logic [8:0] xo9;
        logic xo_arith, xo_carry;
        cplx_t c;
        opcd = insn[31:26]; xo10 = insn[10:1]; xo9 = insn[9:1];
        c = '0; c.ok = 1'b1; c.swap_ok = 1'b1;
        xo_arith = 1'b0; xo_carry = 1'b0;
        case (xo9)
            9'd266, 9'd40, 9'd104, 9'd235, 9'd75, 9'd11, 9'd491, 9'd459: xo_arith = 1'b1;
            9'd10, 9'd138, 9'd234, 9'd202, 9'd8, 9'd136, 9'd232, 9'd200: begin xo_arith = 1'b1; xo_carry = 1'b1; end
            default: ;
        endcase
        case (opcd)
            6'd3, 6'd10, 6'd11, 6'd16, 6'd18: ;                        // twi, cmpli, cmpi, bc, b
            6'd19: c.ok = (xo10 != 10'd50);                            // CR logic, branches; not rfi
            6'd7, 6'd14, 6'd15: c.w_rt = 1'b1;                         // mulli, addi, addis
            6'd8, 6'd12, 6'd13: begin c.w_rt = 1'b1; c.w_ca = 1'b1; end    // subfic, addic(.)
            6'd20, 6'd21, 6'd23, 6'd24, 6'd25, 6'd26, 6'd27, 6'd28, 6'd29: c.w_ra = 1'b1;
            6'd32, 6'd34, 6'd40, 6'd42: c.w_rt = 1'b1;                 // lwz, lbz, lhz, lha
            6'd33, 6'd35, 6'd41, 6'd43: begin c.w_rt = 1'b1; c.w_ra = 1'b1; end   // with update
            6'd36, 6'd38, 6'd44: ;                                     // stw, stb, sth
            6'd37, 6'd39, 6'd45: c.w_ra = 1'b1;                        // with update
            6'd31: begin
                if (xo_arith) begin
                    c.w_rt = 1'b1; c.w_ca = xo_carry; c.w_so = insn[10];
                end else if (xo10 == 10'd0 || xo10 == 10'd32) begin    // cmp, cmpl
                end else begin
                    c.w_rt = 1'b1; c.w_ra = 1'b1;                      // any other: assume both fields
                    c.w_ca = (xo10 == 10'd792) || (xo10 == 10'd824) || (xo10 == 10'd512);
                    c.w_so = (xo10 == 10'd512);                        // mcrxr
                    case (xo10)
                        10'd146, 10'd467, 10'd210, 10'd242, 10'd306, 10'd370,       // mtmsr, mtspr, mtsr, mtsrin, tlbie, tlbia
                        10'd597, 10'd533, 10'd725, 10'd661, 10'd1014,               // string ops, dcbz
                        10'd535, 10'd567, 10'd599, 10'd631, 10'd663, 10'd695,       // FP loads and stores
                        10'd727, 10'd759, 10'd983: c.ok = 1'b0;
                        10'd339, 10'd371: c.swap_ok = 1'b0;                         // mfspr, mftb
                        default: ;
                    endcase
                end
            end
            default: c.ok = 1'b0;                                      // lmw, stmw, FP, sc, anything else
        endcase
        case (opcd)
            6'd10, 6'd11, 6'd13, 6'd16, 6'd19, 6'd28, 6'd29: c.cr_touch = 1'b1;
            6'd20, 6'd21, 6'd23: c.cr_touch = insn[0];
            6'd31: c.cr_touch = insn[0] || xo10 == 10'd0 || xo10 == 10'd32 || xo10 == 10'd19 || xo10 == 10'd144 || xo10 == 10'd512;
            default: ;
        endcase
        if (!c.ok) c.swap_ok = 1'b0;
        cplx = c;
    endfunction

    cplx_t c;
    assign c = cplx(insn);
    wire [2:0] u = ppc_pkg::gpr_uses(insn);
    always_comb begin
        k = '0;
        k.s_ok = s_ok; k.s_wr_en = s_wr_en; k.s_ca_we = s_ca_we; k.s_cr_we = s_cr_we;
        k.s_rd_ra = s_rd_ra; k.s_rd_rb = s_rd_rb; k.s_rd_rs = s_rd_rs; k.s_rd_ca = s_rd_ca; k.s_wr_idx = s_wr_idx;
        k.ok = c.ok; k.swap_ok = c.swap_ok; k.w_rt = c.w_rt; k.w_ra = c.w_ra; k.w_ca = c.w_ca; k.w_so = c.w_so;
        k.cr_touch = c.cr_touch;
        k.u_ra = u[2]; k.u_rb = u[1]; k.u_rs = u[0];
        k.bc_rel = (insn[31:26] == 6'd16) && !insn[1];              // (not the absolute-address form)
    end
endmodule

module ppc_pair (
    input  logic [31:0] q0_insn, q1_insn,    // (register fields only)
    input  ppc_pkg::pclass_t k0, k1,
    output logic        pair,
    output logic        swap,
    output logic        late        // swap, and Q1 is a bc to be checked a cycle later
);
    wire [4:0] q0_rt = q0_insn[25:21], q0_ra = q0_insn[20:16];
    wire [4:0] q1_rt = q1_insn[25:21], q1_ra = q1_insn[20:16], q1_rb = q1_insn[15:11];

    // pair: Q1 (simple) against what Q0 writes. A compare or record form reads XER[SO].
    wire p_dep_rt = k0.w_rt && ((k1.s_rd_ra && q1_ra == q0_rt) || (k1.s_rd_rb && q1_rb == q0_rt) || (k1.s_rd_rs && q1_rt == q0_rt));
    wire p_dep_ra = k0.w_ra && ((k1.s_rd_ra && q1_ra == q0_ra) || (k1.s_rd_rb && q1_rb == q0_ra) || (k1.s_rd_rs && q1_rt == q0_ra));
    assign pair = k0.ok && k1.s_ok && !p_dep_rt && !p_dep_ra && !(k1.s_rd_ca && k0.w_ca) && !(k1.s_cr_we && k0.w_so);

    // swap: Q1 (any) against the one GPR Q0 (simple) writes
    wire s_rd = (k1.u_ra && q1_ra == k0.s_wr_idx) || (k1.u_rb && q1_rb == k0.s_wr_idx) || (k1.u_rs && q1_rt == k0.s_wr_idx);
    wire s_wr = (k1.w_rt && q1_rt == k0.s_wr_idx) || (k1.w_ra && q1_ra == k0.s_wr_idx);
    assign swap = !pair && k0.s_ok && !k0.s_ca_we && k1.swap_ok && !(k0.s_wr_en && (s_rd || s_wr)) &&
                  !(k0.s_cr_we && k1.cr_touch && !k1.bc_rel);
    assign late = swap && k0.s_cr_we && k1.bc_rel;
endmodule
