// Small shared helpers for g3core.
package ppc_pkg;

    function automatic logic [31:0] bswap32(input logic [31:0] x);
        bswap32 = {x[7:0], x[15:8], x[23:16], x[31:24]};
    endfunction

    // Format raw (right-aligned, zero-extended) memory data for a load.
    function automatic logic [31:0] ld_format(input logic [31:0] d, input logic [1:0] size,
                                              input logic sext, input logic brev);
        if (brev)      ld_format = (size == 2'd1) ? {16'd0, d[7:0], d[15:8]} : bswap32(d);
        else if (sext) ld_format = {{16{d[15]}}, d[15:0]};
        else           ld_format = d;
    endfunction

    // Single <-> double format conversion as done by lfs / stfs (exact, no rounding
    // and no exceptions; stfs of a value outside single range is undefined).
    function automatic logic [63:0] sgl2dbl(input logic [31:0] w);
        int lz;
        logic [22:0] f;
        if (w[30:23] == 8'hFF)      sgl2dbl = {w[31], 11'h7FF, w[22:0], 29'd0};
        else if (w[30:23] != 8'd0)  sgl2dbl = {w[31], w[30], {3{~w[30]}}, w[29:0], 29'd0};
        else if (w[22:0] == 23'd0)  sgl2dbl = {w[31], 63'd0};
        else begin
            lz = 0;
            for (int i = 0; i < 23; i++) if (w[i]) lz = 22 - i;
            f = w[22:0] << (lz + 1);
            sgl2dbl = {w[31], 11'(1023 - 126 - (lz + 1)), f, 29'd0};
        end
    endfunction

    function automatic logic [31:0] dbl2sgl(input logic [63:0] d);
        logic [63:0] m;
        if (d[62:52] > 11'd896)       dbl2sgl = {d[63:62], d[58:29]};
        else if (d[62:52] >= 11'd874) begin
            m = {11'd0, 1'b1, d[51:0]} >> (11'd926 - d[62:52]);
            dbl2sgl = {d[63], m[30:0]};
        end else                      dbl2sgl = {d[63], 31'd0};
    endfunction

    // Final value of a load. Three cases:
    //   mrg: string load, one byte OR-ed into position pos of the register being assembled
    //   acc: page-crossing load done a byte at a time, shifting into an accumulator
    //   s2d: lfs, the word is converted to double and one half of it written
    //   otherwise an ordinary load
    function automatic logic [31:0] ld_result(input logic [31:0] d, input logic [1:0] fsize,
                                              input logic sext, input logic brev,
                                              input logic mrg, input logic [1:0] pos,
                                              input logic acc, input logic [31:0] base,
                                              input logic [1:0] s2d);
        logic [63:0] dd;
        dd = sgl2dbl(d);
        if (s2d[1])   ld_result = s2d[0] ? dd[31:0] : dd[63:32];     // lfs: half of the converted value
        else if (mrg) ld_result = base | ({24'd0, d[7:0]} << (5'd24 - {pos, 3'b000}));
        else     ld_result = ld_format(acc ? {base[23:0], d[7:0]} : d, fsize, sext, brev);
    endfunction

    // Exception entry helpers (shared so every exception path agrees)
    function automatic logic [31:0] exc_msr(input logic [31:0] msr);
        exc_msr = msr & 32'h0000_1040;                 // keep ME and IP only
    endfunction
    function automatic logic [31:0] exc_srr1(input logic [31:0] msr);
        exc_srr1 = msr & 32'h87C0_FFFF;
    endfunction
    function automatic logic [31:0] exc_vector(input logic [31:0] msr, input logic [19:0] vec);
        exc_vector = {msr[6] ? 12'hFFF : 12'h000, vec};
    endfunction


    // Which of the RA, RB and RS/RT fields may an instruction read as GPRs?
    // {ra, rb, rs}. Errs on the side of "read". (Multi-step instructions read
    // further registers through the sequencer; not covered here.)
    function automatic logic [2:0] gpr_uses(input logic [31:0] insn);
        logic ra, rb, rs;
        ra = 1'b1; rb = 1'b0; rs = 1'b1;
        case (insn[31:26])
            6'd16, 6'd18, 6'd19: begin ra = 0; rs = 0; end                         // branches, CR ops
            6'd14, 6'd15, 6'd12, 6'd13, 6'd8, 6'd7, 6'd11, 6'd10,                  // D-form arith/cmp
            6'd32, 6'd33, 6'd34, 6'd35, 6'd40, 6'd41, 6'd42, 6'd43,                // D-form loads
            6'd46, 6'd47: rs = 0;                                                  // lmw / stmw
            6'd23: rb = 1;                                                         // rlwnm
            6'd59, 6'd63: rb = 1;                                                  // FP: all ports may be read
            6'd31: begin
                rb = 1;
                case (insn[9:1])
                    9'd266, 9'd10, 9'd138, 9'd234, 9'd202, 9'd40, 9'd8, 9'd136, 9'd232,
                    9'd200, 9'd104, 9'd235, 9'd75, 9'd11, 9'd491, 9'd459: rs = 0;
                    default: case (insn[10:1])
                        10'd0, 10'd32, 10'd19, 10'd83, 10'd339, 10'd371, 10'd512,
                        10'd23, 10'd55, 10'd87, 10'd119, 10'd279, 10'd311, 10'd343, 10'd375,
                        10'd534, 10'd790: rs = 0;
                        default: ;
                    endcase
                endcase
            end
            default: ;
        endcase
        gpr_uses = {ra, rb, rs};
    endfunction

    // What the pipeline needs to know about an instruction to decide whether
    // it can share a cycle with its neighbour (see ppc_pair.sv). Worked out
    // once, as the instruction enters the fetch queue.
    typedef struct packed {
        // as a simple instruction, in the second lane (from ppc_alu2)
        logic       s_ok, s_wr_en, s_ca_we, s_cr_we, s_rd_ra, s_rd_rb, s_rd_rs, s_rd_ca;
        logic [4:0] s_wr_idx;
        // in ppc_exec
        logic       ok;        // may share a cycle at all
        logic       swap_ok;   //   and as the younger of the two
        logic       w_rt, w_ra, w_ca, w_so;
        logic       cr_touch;  // may read or write the CR
        logic       u_ra, u_rb, u_rs;   // gpr_uses
        logic       bc_rel;    // conditional branch, relative
    } pclass_t;
endpackage
