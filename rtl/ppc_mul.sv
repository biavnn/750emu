// Multi-cycle 32x32 integer multiplier for mulli / mullw / mulhw / mulhwu.
// One 33x33 signed multiply serves all four (operands sign- or zero-extended
// by the caller), with the operands and the product registered so the
// multiply runs register to register: a result takes two cycles.
// Same handshake as the divider and the FPU: hold `req` with stable operands
// until `done`, then pulse `clear`.

module ppc_mul (
    input  logic               clk,
    input  logic               rst,
    input  logic               req,
    input  logic               clear,
    output logic               done,
    input  logic signed [32:0] a, b,
    output logic [63:0]        p
);
    logic               busy;
    logic signed [32:0] ar, br;
    logic signed [65:0] p1;

    assign p = p1[63:0];

    // data path: no reset, so the registers can be absorbed into the DSP blocks
    always_ff @(posedge clk) begin
        if (req && !busy && !done) begin ar <= a; br <= b; end
        p1 <= ar * br;
    end

    always_ff @(posedge clk) begin
        if (rst || clear) begin
            busy <= 1'b0; done <= 1'b0;
        end else if (!busy && !done) begin
            if (req) busy <= 1'b1;                    // operands latched
        end else if (busy) begin
            busy <= 1'b0; done <= 1'b1;               // product registered
        end
    end
endmodule
