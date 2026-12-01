// Synthesis top: the pipelined core with its instruction and data caches,
// exposing only the memory-side request/response buses and the interrupt
// input. This is what the FPGA SoC will instantiate; soc_top.sv is the
// simulation SoC (memory model, UART) and is not synthesisable.
//
// The core's retire-trace and performance-counter outputs are left
// unconnected, so synthesis removes the logic that only feeds them.

module g3core_top #(
    parameter logic [31:0] RESET_PC = 32'h0000_0100,
    parameter int          ICACHE_SETS = 512,  ICACHE_WAYS = 4,   // 32-byte lines per way, ways (64 KiB)
    parameter int          DCACHE_SETS = 2048, DCACHE_WAYS = 1,     // 64 KiB, direct-mapped (the early read needs one way)
    parameter bit ICACHE_PREFETCH = 1
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        irq,
    // instruction memory bus (word reads)
    output logic        ibus_req,
    input  logic        ibus_gnt,
    output logic [31:0] ibus_addr,
    input  logic        ibus_rvalid,
    input  logic [31:0] ibus_rdata,
    // data memory bus
    output logic        dbus_req,
    input  logic        dbus_gnt,
    output logic [31:0] dbus_addr,
    output logic [1:0]  dbus_size,
    output logic        dbus_we,
    output logic [31:0] dbus_wdata,
    input  logic        dbus_rvalid,
    input  logic [31:0] dbus_rdata
);
    logic        cibus_req, cibus_gnt, cibus_rvalid, cdbus_req, cdbus_gnt, cdbus_we, cdbus_rvalid;
        logic        pk_ok;
        logic [26:0] pk_line;
        logic [31:0] pk_addr, pk_word;
    logic [31:0] cibus_addr, cibus_rdata, cdbus_addr, cdbus_wdata, cdbus_rdata;
    logic [1:0]  cdbus_size;
    logic        icache_flush;
    logic [1:0]  i_size_unused;
    logic        i_we_unused;
    logic [31:0] i_wdata_unused;
    logic        cibus_rvalid2, d_rv2_unused;
    logic [31:0] cibus_rdata2, d_rd2_unused;

    cache #(.SETS(ICACHE_SETS), .WAYS(ICACHE_WAYS), .PREFETCH(ICACHE_PREFETCH), .PAIR(1)) u_icache (
        .clk, .rst, .flush(icache_flush),
        .c_req(cibus_req), .c_gnt(cibus_gnt), .c_addr(cibus_addr), .c_size(2'd2), .c_we(1'b0),
        .c_wdata(32'd0), .c_rvalid(cibus_rvalid), .c_rdata(cibus_rdata),
        .c_rvalid2(cibus_rvalid2), .c_rdata2(cibus_rdata2),
        .m_req(ibus_req), .m_gnt(ibus_gnt), .m_addr(ibus_addr), .m_size(i_size_unused),
        .m_we(i_we_unused), .m_wdata(i_wdata_unused), .m_rvalid(ibus_rvalid), .m_rdata(ibus_rdata),
.pk_addr(32'd0), .pk_ok(), .pk_line(), .pk_word()
    );
    cache #(.SETS(DCACHE_SETS), .WAYS(DCACHE_WAYS), .PEEK(DCACHE_WAYS == 1)) u_dcache (
        .clk, .rst, .flush(1'b0),
        .c_req(cdbus_req), .c_gnt(cdbus_gnt), .c_addr(cdbus_addr), .c_size(cdbus_size), .c_we(cdbus_we),
        .c_wdata(cdbus_wdata), .c_rvalid(cdbus_rvalid), .c_rdata(cdbus_rdata),
        .c_rvalid2(d_rv2_unused), .c_rdata2(d_rd2_unused),
        .m_req(dbus_req), .m_gnt(dbus_gnt), .m_addr(dbus_addr), .m_size(dbus_size),
        .m_we(dbus_we), .m_wdata(dbus_wdata), .m_rvalid(dbus_rvalid), .m_rdata(dbus_rdata),
                .pk_addr, .pk_ok, .pk_line, .pk_word
    );

    ppc_pipe #(.RESET_PC(RESET_PC)) u_core (
        .clk, .rst, .irq,
        .ibus_req(cibus_req), .ibus_gnt(cibus_gnt), .ibus_addr(cibus_addr),
        .ibus_rvalid(cibus_rvalid), .ibus_rdata(cibus_rdata), .icache_flush,
        .ibus_rvalid2(cibus_rvalid2), .ibus_rdata2(cibus_rdata2),
        .dbus_req(cdbus_req), .dbus_gnt(cdbus_gnt), .dbus_addr(cdbus_addr), .dbus_size(cdbus_size),
        .dbus_we(cdbus_we), .dbus_wdata(cdbus_wdata), .dbus_rvalid(cdbus_rvalid), .dbus_rdata(cdbus_rdata),
            .pk_addr, .pk_ok, .pk_line, .pk_word,
        .instret(), .cycles(),
        .tr_valid(), .tr_pc(), .tr_insn(), .tr_rf_we(), .tr_rf_idx(), .tr_rf_val(),
        .tr_up_we(), .tr_up_idx(), .tr_up_val(), .tr_cr(), .tr_xer(), .tr_lr(), .tr_ctr(), .tr_msr(), .tr_exc(),
        .tr_st(), .tr_st_addr(), .tr_st_data(), .tr_st_size(),
        .tr2_valid(), .tr2_pc(), .tr2_insn(), .tr2_rf_we(), .tr2_rf_idx(), .tr2_rf_val(),
        .tr2_cr(), .tr2_xer(), .tr2_lr(), .tr2_ctr(), .tr2_msr(), .tr2_first(),
        .stall_ld_use(), .flush_branch()
    );
endmodule
