// Cache with 32-byte lines for the g3core request/response bus: direct-mapped
// (WAYS = 1) or set-associative (WAYS a power of two).
//
//   core side:   c_*  (slave)   one request outstanding, response >= 1 cycle later
//   memory side: m_*  (master)  same protocol
//
// Read hits answer in the cycle after the request and a new request can be
// accepted in that same cycle, so a stream of hits runs at one access per
// cycle. A read miss fetches the whole line (8 word reads, issued back to
// back) and then answers. Writes are write-through with no allocation: a hit
// updates the cached word, and every write is forwarded to memory, so memory
// is always current and the cache never holds dirty data. A write is
// acknowledged to the core as soon as memory accepts it, so a stream of stores
// also runs at one per cycle when memory keeps up.
//
// This relies on the bus rule that a slave grants a new request only once the
// previous response has been delivered (in that same cycle at the latest): the
// response to a forwarded write is never mistaken for a later read's data.
//
// Not cached (forwarded unchanged): addresses in the I/O region 0xFxxx_xxxx and
// accesses that straddle a word boundary; such a write invalidates the lines
// it touches. `flush` invalidates everything (used for icbi and HID0[ICFI]).
//
// Tag and data arrays are read synchronously, as block RAM requires; each way
// has its own pair, and all ways of the set are read together.
//
// Replacement: a way that is not valid if there is one, otherwise the way a
// per-set pointer names. The pointer is moved off a way whenever that way is
// used (hit or filled), so with two ways it is least-recently-used.
//
// PREFETCH = 1 (read-only caches: the instruction cache) adds next-line
// prefetch. After a miss on line L, and again the first time a prefetched
// line is used, line L+1 is fetched in the background if it is in the same
// 4 KiB page and not already cached, while the core carries on with hits.
// Whether L+1 is cached is found by reading its tags through the normal read
// port: during the miss's own fill, or in one cycle taken from the core when
// a prefetched line is first used. Anything else that needs memory waits for
// a background fetch to finish. Writes are not supported with PREFETCH.
//
// PAIR = 1 makes a read hit of the first word of an 8-byte pair also return
// the word after it (c_rdata2, with c_rvalid2), for the pipeline's two-wide
// fetch. The data array is then two arrays, even and odd words.

module cache #(
    parameter int SETS = 1024,               // lines per way; 1024 x 32 bytes = 32 KiB per way
    parameter int WAYS = 1,
    parameter bit PREFETCH = 0,
    parameter bit PAIR = 0,
    parameter bit PAIR_JITTER = 0,           // simulation: withhold the second word at random
    parameter int GENW = 8,                  // PREFETCH: width of the flush generation number
    parameter bit PEEK = 0                   // second, read-only look into the arrays (WAYS = 1 only): see pk_*
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        flush,
    input  logic        c_req,
    output logic        c_gnt,
    input  logic [31:0] c_addr,
    input  logic [1:0]  c_size,
    input  logic        c_we,
    input  logic [31:0] c_wdata,
    output logic        c_rvalid,
    output logic [31:0] c_rdata,
    output logic        c_rvalid2,
    output logic [31:0] c_rdata2,
    output logic        m_req,
    input  logic        m_gnt,
    output logic [31:0] m_addr,
    output logic [1:0]  m_size,
    output logic        m_we,
    output logic [31:0] m_wdata,
    input  logic        m_rvalid,
    input  logic [31:0] m_rdata,
    // Peek (PEEK = 1): every cycle the word at pk_addr is read from a second
    // copy of the arrays, whatever else the cache is doing, and nothing
    // changes because of it. A cycle later: pk_word is that word, pk_line the
    // line address (addr[31:5]) the set holds, and pk_ok says the line is
    // valid and its set was not being written or filled in the cycle of the
    // read. The reader must compare pk_line with the address it meant
    // (the set is chosen by pk_addr, which need not be a physical address).
    input  logic [31:0] pk_addr,
    output logic        pk_ok,
    output logic [26:0] pk_line,
    output logic [31:0] pk_word
);
    localparam int IW   = $clog2(SETS);
    localparam int TAGW = 32 - 5 - IW;
    localparam int WW   = (WAYS > 1) ? $clog2(WAYS) : 1;

    // Valid bits are kept in the tag RAM, as a valid bit and the number of
    // the flush generation the line was written in: a line is valid if its
    // number is the current one, so a flush is one increment. When the number
    // wraps, and after reset, every entry is rewritten as not valid (`sw_*`,
    // one set per cycle) before the cache accepts anything. They are read
    // with the tags, when a request is accepted, so nothing may change a
    // set's valid bits while a request that has read them is being served:
    // a write that invalidates (one across a word boundary) holds off the
    // next request until its tag writes are done (INV2).
    localparam bit VRAM = 1'b1;
    logic [GENW-1:0] cur_gen;
    logic            sw_pend;                 // sweep in progress: nothing is valid
    logic [IW-1:0]   sw_idx;
    logic            rd_v [WAYS];             // registered with rd_tag
    logic [GENW-1:0] rd_gen [WAYS];
    // replacement pointer per set: any value is a legal way, so no reset (LUT RAM)
    (* ram_style = "distributed" *) logic [WW-1:0] vict [SETS];
    initial for (int i = 0; i < SETS; i++) vict[i] = '0;

    typedef enum logic [3:0] { IDLE, LOOKUP, FILL_REQ, FILL_RSP, REREAD, FWD_REQ, FWD_RSP, NLCHK, WAITBG, INV2 } state_t;
    state_t state;

    // the request being served
    logic [31:0] q_addr, q_wdata;
    logic [1:0]  q_size;
    logic        q_we;
    // registered array outputs for q_addr. The data array's read register is
    // kept a plain synchronous read so it maps onto the block RAM output
    // register; a write that lands in the cycle of the read is supplied from
    // a separate bypass register instead.
    logic [31:0]     ram_word [WAYS];
    logic [31:0]     ram_odd [WAYS];           // PAIR: the odd word of the pair read
    logic [31:0]     byp_word;
    logic            byp;
    logic [TAGW-1:0] rd_tag [WAYS];
    logic [WW-1:0]   fill_way;                // way being filled
    logic [2:0]      cnt;
    logic            fill_cancel;
    logic [63:0]     n_hit, n_miss, n_pf;

    // next-line prefetch
    typedef enum logic [1:0] { BG_INV, BG_REQ, BG_RSP, BG_DONE } bg_t;
    logic            bg_act, bg_cancel;       // background fetch in progress
    bg_t             bg_ph;
    logic [26:0]     bg_line;                 //   line address (addr[31:5])
    logic [2:0]      bg_cnt;
    logic [WW-1:0]   bg_way;
    logic            pf_valid, q_is_pf;       // last prefetched line, not used yet; the request is for it
    logic [26:0]     pf_line;

    wire [IW-1:0]   q_idx  = q_addr[5 +: IW];
    wire [TAGW-1:0] q_tag  = q_addr[31 -: TAGW];
    wire [2:0]      q_nb   = (q_size == 2'd2) ? 3'd4 : (q_size == 2'd1) ? 3'd2 : 3'd1;
    wire            q_split = ({1'b0, q_addr[1:0]} + q_nb) > 3'd4;       // crosses a word boundary
    wire            q_cacheable = (q_addr[31:28] != 4'hF) && !q_split;
    // The valid bits are as they were when the tags were read. The only way a
    // line stops being valid after that without a flush is a background fetch
    // starting to replace it, and the data read with the tags is still that
    // line's data.
    logic            vq [WAYS], vn [WAYS];    // valid: way w of the set of q_idx, of nl_idx
    always_comb for (int w = 0; w < WAYS; w++) begin
        vq[w] = rd_v[w] && rd_gen[w] == cur_gen && !sw_pend;
        vn[w] = vq[w];                               // (rd_* hold the set of nl_idx when vn is used)
    end
    logic            hit;
    logic [WW-1:0]   hit_way, inv_way, victim;
    logic            inv_any;
    always_comb begin
        hit = 1'b0; hit_way = '0; inv_any = 1'b0; inv_way = '0;
        for (int w = WAYS - 1; w >= 0; w--) begin
            if (vq[w] && rd_tag[w] == q_tag) begin hit = 1'b1; hit_way = WW'(w); end
            if (!vq[w]) begin inv_any = 1'b1; inv_way = WW'(w); end
        end
        victim = inv_any ? inv_way : WW'(int'(vict[q_idx]) % WAYS);
    end
    wire  [31:0]     rd_word = byp ? byp_word : ram_word[hit_way];
    wire            hit_rd = (state == LOOKUP) && q_cacheable && hit && !q_we;

    // The line after the one being served: is it cached, and if not, where would it go?
    wire [26:0]     nl_line = q_addr[31:5] + 27'd1;
    wire [IW-1:0]   nl_idx  = nl_line[0 +: IW];
    wire [TAGW-1:0] nl_tag  = nl_line[26 -: TAGW];
    wire            nl_ok   = PREFETCH && (q_addr[11:5] != 7'h7F) && (q_addr[31:28] != 4'hF);
    logic           nl_hit, nl_inv_any;
    logic [WW-1:0]  nl_inv_way;
    always_comb begin
        nl_hit = 1'b0; nl_inv_any = 1'b0; nl_inv_way = '0;
        for (int w = WAYS - 1; w >= 0; w--) begin
            if (vn[w] && rd_tag[w] == nl_tag) nl_hit = 1'b1;     // (rd_tag holds the tags of nl_idx when this is used)
            if (!vn[w]) begin nl_inv_any = 1'b1; nl_inv_way = WW'(w); end
        end
    end
    wire [WW-1:0]   nl_victim = nl_inv_any ? nl_inv_way : WW'(int'(vict[nl_idx]) % WAYS);
    wire            pf_first  = PREFETCH && (state == LOOKUP) && q_is_pf;   // first use of the prefetched line
    wire            nl_read   = PREFETCH && ((state == FILL_REQ) || pf_first);
    wire [IW-1:0]   bg_idx    = bg_line[0 +: IW];
    wire            bg_next   = bg_act && (bg_ph == BG_RSP) && m_rvalid && (bg_cnt != 3'd7);
    wire            bg_req    = bg_act && ((bg_ph == BG_REQ) || bg_next);
    wire            bg_word   = bg_act && (bg_ph == BG_RSP) && m_rvalid;

    // big-endian byte lanes inside the cached word
    wire [2:0]  q_lane = 3'd4 - {1'b0, q_addr[1:0]} - q_nb;            // bytes to the right of the access
    wire [4:0]  q_sh   = {q_lane[1:0], 3'b000};
    wire [31:0] q_mask = ((q_size == 2'd2) ? 32'hFFFF_FFFF : (q_size == 2'd1) ? 32'h0000_FFFF : 32'h0000_00FF) << q_sh;
    wire [31:0] wr_word = (rd_word & ~q_mask) | ((q_wdata << q_sh) & q_mask);

    wire wr_now    = (state == LOOKUP) && q_we;              // forward the write straight away
    wire wr_done   = wr_now && m_gnt;
    wire fill_next = (state == FILL_RSP) && m_rvalid && (cnt != 3'd7);   // next word, back to back
    wire filling   = (state == FILL_REQ) || fill_next;

    // a write that is not done through the array (it crosses a word boundary)
    // makes the lines it touches not valid: the set of its first byte now,
    // the set of its last byte in the next cycle (INV2)
    wire   wr_inv   = (state == LOOKUP) && q_we && !q_cacheable && (q_addr[31:28] != 4'hF);
    assign c_gnt    = (((state == IDLE) || (state == NLCHK)) && !(VRAM && sw_pend)) || (hit_rd && !pf_first) || (wr_done && !wr_inv);
    wire   take     = c_req && c_gnt;
    assign c_rvalid = hit_rd || wr_done || (state == FWD_RSP && m_rvalid);
    assign c_rdata  = hit_rd ? ((rd_word & q_mask) >> q_sh) : m_rdata;
    logic [15:0] pj_lfsr;
    always_ff @(posedge clk) if (rst) pj_lfsr <= 16'hACE1; else pj_lfsr <= {pj_lfsr[14:0], pj_lfsr[15] ^ pj_lfsr[13] ^ pj_lfsr[12] ^ pj_lfsr[10]};
    assign c_rvalid2 = PAIR && hit_rd && !q_addr[2] && !(PAIR_JITTER && pj_lfsr[3] && pj_lfsr[7]);
    assign c_rdata2  = ram_odd[hit_way];

    assign m_req   = filling || (state == FWD_REQ) || wr_now || bg_req;
    assign m_addr  = bg_req  ? {bg_line, bg_next ? bg_cnt + 3'd1 : bg_cnt, 2'b00} :
                     filling ? {q_addr[31:5], fill_next ? cnt + 3'd1 : cnt, 2'b00} : q_addr;
    assign m_size  = (filling || bg_req) ? 2'd2 : q_size;
    assign m_we    = wr_now;
    assign m_wdata = q_wdata;

    // synchronous array read: for a newly accepted request, or again after a fill
    // The arrays are read whenever a request could be accepted, whether or not
    // one arrives (if none does, what was read is never used): the enable then
    // depends only on this cache's state, not on the core's request.
    wire             rd_en   = c_gnt || (state == REREAD) || nl_read;
    // (no request can be accepted in REREAD or during a next-line read, so the
    // address need not depend on `take`)
    wire [31:0]      rd_addr = (state == REREAD) ? q_addr : nl_read ? {nl_line, 5'd0} : c_addr;
    wire [IW-1:0]    rd_idx  = rd_addr[5 +: IW];
    wire [IW-1:0]    q_idx2  = IW'((q_addr + 32'd3) >> 5);              // line of the last byte

    // The data array's single write port: a write hit updates the word, a fill
    // writes the line one word per response.
    wire              dw_fill = (state == FILL_RSP) && m_rvalid;
    wire              dw_en   = !rst && (dw_fill || bg_word || (state == LOOKUP && q_we && q_cacheable && hit));
    wire [IW+2:0]     dw_addr = bg_word ? {bg_idx, bg_cnt} : dw_fill ? {q_idx, cnt} : {q_idx, q_addr[4:2]};
    wire [31:0]       dw_data = (dw_fill || bg_word) ? m_rdata : wr_word;
    wire [WW-1:0]     dw_way  = bg_word ? bg_way : dw_fill ? fill_way : hit_way;
    wire              bg_last = bg_word && (bg_cnt == 3'd7);
    wire              tag_we  = !rst && ((dw_fill && (cnt == 3'd7)) || bg_last);   // the line's last word: record its tag
    wire [WW-1:0]     tw_way  = bg_last ? bg_way : fill_way;
    wire [IW-1:0]     tw_idx  = bg_last ? bg_idx : q_idx;
    wire [TAGW-1:0]   tw_tag  = bg_last ? bg_line[26 -: TAGW] : q_tag;
    // Tag RAM entry: {valid, generation, tag}. Besides a line's tag, two
    // things are written through the same port, both as "not valid": the way
    // a background fetch is about to replace (before any of it is
    // overwritten: the first word arrives two cycles later at the earliest),
    // and every set in turn during a sweep, in cycles the port is free.
    wire              tw_v    = tag_we && !flush && (bg_last ? !bg_cancel : !fill_cancel);
    wire              inv_we  = VRAM && !rst && bg_act && (bg_ph == BG_INV);
    wire              x_inv   = !rst && (wr_inv || (state == INV2));              // all ways
    wire              sw_we   = VRAM && !rst && sw_pend && !tag_we && !inv_we && !x_inv;
    wire [IW-1:0]     ta_idx  = sw_we ? sw_idx : inv_we ? bg_idx : (state == INV2) ? q_idx2 : tw_idx;

    for (genvar g = 0; g < WAYS; g++) begin : g_way
        logic [TAGW+GENW:0] tags [SETS];
        initial for (int i = 0; i < SETS; i++) tags[i] = '0;
        wire t_we = (tag_we && tw_way == WW'(g)) || (inv_we && bg_way == WW'(g)) || sw_we || x_inv;
        always_ff @(posedge clk) if (t_we) tags[ta_idx] <= {tw_v, cur_gen, tw_tag};
        always_ff @(posedge clk) if (rd_en) {rd_v[g], rd_gen[g], rd_tag[g]} <= tags[rd_idx];
        if (PAIR) begin : g_pair
            logic [31:0] data_e [SETS * 4];
            logic [31:0] data_o [SETS * 4];
            logic [31:0] ram_e;
            always_ff @(posedge clk) if (dw_en && dw_way == WW'(g) && !dw_addr[0]) data_e[dw_addr[IW+2:1]] <= dw_data;
            always_ff @(posedge clk) if (dw_en && dw_way == WW'(g) &&  dw_addr[0]) data_o[dw_addr[IW+2:1]] <= dw_data;
            always_ff @(posedge clk) if (rd_en) begin
                ram_e      <= data_e[{rd_idx, rd_addr[4:3]}];
                ram_odd[g] <= data_o[{rd_idx, rd_addr[4:3]}];
            end
            assign ram_word[g] = q_addr[2] ? ram_odd[g] : ram_e;
        end else begin : g_single
            logic [31:0] data [SETS * 8];
            logic [31:0] ram_q;
            always_ff @(posedge clk) if (dw_en && dw_way == WW'(g)) data[dw_addr] <= dw_data;
            always_ff @(posedge clk) if (rd_en) ram_q <= data[{rd_idx, rd_addr[4:2]}];
            assign ram_word[g] = ram_q;
            assign ram_odd[g]  = 32'd0;
        end
    end

    if (PEEK) begin : g_peek
        logic [TAGW+GENW:0] ptags [SETS];
        logic [31:0]     pdata [SETS * 8];
        logic [TAGW-1:0] pk_tag;
        logic [GENW-1:0] pk_gen;
        logic [IW-1:0]   pk_idx;
        logic            pk_busy, pk_v, pk_wr;
        logic [IW-1:0]   pk_q1, pk_q2;
        initial for (int i = 0; i < SETS; i++) ptags[i] = '0;
        always_ff @(posedge clk) if (g_way[0].t_we) ptags[ta_idx] <= {tw_v, cur_gen, tw_tag};
        always_ff @(posedge clk) if (dw_en) pdata[dw_addr] <= dw_data;
        always_ff @(posedge clk) begin
            {pk_v, pk_gen, pk_tag} <= ptags[pk_addr[5 +: IW]];
            pk_word <= pdata[pk_addr[2 +: IW + 3]];
            pk_idx  <= pk_addr[5 +: IW];
            // Not while the set read is being replaced (its old tag stays
            // valid until the last word arrives) or a write to it is in the
            // cache. Everything the cache writes is in the set of the request
            // it is serving (or the next, for a write across a line boundary).
            // What the cache was doing is registered here and compared with
            // the set read a cycle later, to keep pk_addr's path short.
            pk_wr   <= (state == LOOKUP && q_we) || (state == INV2) || (state == FILL_REQ) || (state == FILL_RSP) || (state == REREAD);
            pk_q1   <= q_idx; pk_q2 <= q_idx2;
            pk_busy <= rst || flush;
        end
        assign pk_ok   = !pk_busy && !(pk_wr && (pk_q1 == pk_idx || pk_q2 == pk_idx)) && pk_v && (pk_gen == cur_gen) && !sw_pend;
        assign pk_line = {pk_tag, pk_idx};
    end else begin : g_nopeek
        assign pk_ok = 1'b0; assign pk_line = '0; assign pk_word = '0;
    end

    // replacement pointer: move it off the way just used
    wire              use_hit = (state == LOOKUP) && q_cacheable && hit;
    wire              vict_we = !rst && (tag_we || use_hit);
    wire [WW-1:0]     vict_wd = WW'((int'(tag_we ? tw_way : hit_way) + 1) % WAYS);
    always_ff @(posedge clk) if (vict_we) vict[tag_we ? tw_idx : q_idx] <= vict_wd;

    always_ff @(posedge clk) begin
        if (rd_en) byp <= 1'b0;
        // A request taken in the cycle a write completes must see that write.
        if (take && wr_now && q_cacheable && hit && rd_addr[31:2] == q_addr[31:2]) begin
            byp <= 1'b1; byp_word <= wr_word;
        end

        if (rst) begin
            state <= IDLE; fill_cancel <= 1'b0; cnt <= 3'd0; fill_way <= '0;
            bg_act <= 1'b0; bg_cancel <= 1'b0; bg_ph <= BG_INV; bg_cnt <= 3'd0; bg_way <= '0; bg_line <= '0;
            pf_valid <= 1'b0; pf_line <= '0; q_is_pf <= 1'b0; n_pf <= 0;
            cur_gen <= '0; sw_pend <= VRAM; sw_idx <= '0;
            n_hit <= 0; n_miss <= 0;
        end else begin
            if (flush) begin
                fill_cancel <= 1'b1;
            end
            if (VRAM) begin
                if (sw_we) begin
                    sw_idx <= sw_idx + IW'(1);
                    if (sw_idx == IW'(SETS - 1)) sw_pend <= 1'b0;
                end
                if (flush) begin
                    cur_gen <= cur_gen + GENW'(1);
                    if (&cur_gen) begin sw_pend <= 1'b1; sw_idx <= '0; end   // the number wraps: start again from nothing
                end
            end

            // background fetch of the next line, one word per response like a fill
            if (bg_act) case (bg_ph)
                BG_INV: bg_ph <= BG_REQ;                  // (the way being replaced is marked not valid: inv_we)
                BG_REQ: if (m_gnt) bg_ph <= BG_RSP;
                BG_RSP: if (m_rvalid) begin
                    bg_cnt <= bg_cnt + 3'd1;
                    if (bg_cnt == 3'd7) bg_ph <= BG_DONE;
                    else if (!m_gnt) bg_ph <= BG_REQ;
                end
                // One more cycle after the tag is written: a lookup whose tag
                // read crossed that write sees a miss, finds the fetch still
                // active, waits and reads again.
                default: begin
                    bg_act <= 1'b0;
                    if (!bg_cancel && !flush) begin
                        pf_valid <= 1'b1; pf_line <= bg_line;
                    end
                end
            endcase
            if (flush) begin bg_cancel <= 1'b1; pf_valid <= 1'b0; end

            case (state)
                IDLE: ;
                LOOKUP: begin
                    if (q_we) begin
                        // (repeated harmlessly each cycle while waiting for memory to accept the write)
                        // (a write hit updates the array through dw_* above; one that is not
                        // cacheable makes its lines not valid through x_inv)
                        if (m_gnt) state <= wr_inv ? INV2 : IDLE;   // (IDLE: unless another request is taken below)
                    end else if (q_cacheable && hit) begin
                        n_hit <= n_hit + 64'd1;
                        state <= IDLE;                      // unless another request is taken below
                        if (pf_first) begin pf_valid <= 1'b0; state <= NLCHK; end
                    end else if (bg_act || (VRAM && sw_pend)) begin
                        state <= WAITBG;                    // memory is busy with the background fetch (or: sweep)
                    end else if (!q_cacheable) begin
                        state <= FWD_REQ;
                    end else begin
                        n_miss <= n_miss + 64'd1;
                        cnt <= 3'd0; fill_cancel <= 1'b0; fill_way <= victim;
                        state <= FILL_REQ;
                    end
                end
                INV2:  state <= IDLE;
                NLCHK: state <= IDLE;                       // unless another request is taken below
                WAITBG: if (!bg_act && !(VRAM && sw_pend)) state <= REREAD;
                FILL_REQ: if (m_gnt) state <= FILL_RSP;
                FILL_RSP: if (m_rvalid) begin
                    cnt <= cnt + 3'd1;              // the word is written through dw_* above
                    if (cnt == 3'd7) begin                      // (the tag is written through tag_we above)
                        state <= REREAD;
                    end else if (!m_gnt) state <= FILL_REQ;  // next request already accepted otherwise
                end
                REREAD: state <= LOOKUP;
                FWD_REQ: if (m_gnt) state <= FWD_RSP;
                FWD_RSP: if (m_rvalid) state <= IDLE;
                default: state <= IDLE;
            endcase

            // Start a background fetch of the next line: as a miss's fill ends,
            // or after the tag read made on first use of a prefetched line.
            // rd_tag holds the next line's tags in both cases.
            if (nl_ok && !nl_hit && !bg_act && !flush && !sw_pend &&
                ((state == FILL_RSP && m_rvalid && cnt == 3'd7) || state == NLCHK)) begin
                bg_act <= 1'b1; bg_cancel <= 1'b0; bg_ph <= BG_INV; bg_cnt <= 3'd0;
                bg_line <= nl_line; bg_way <= nl_victim;
                n_pf <= n_pf + 64'd1;
            end

            if (take) begin
                q_addr <= c_addr; q_size <= c_size; q_we <= c_we; q_wdata <= c_wdata;
                q_is_pf <= PREFETCH && pf_valid && (c_addr[31:5] == pf_line);
                state <= LOOKUP;
            end
        end
    end

    final if ($test$plusargs("cachestats"))
        $display("%m: %0d hits, %0d misses, %0d lines prefetched", n_hit, n_miss, n_pf);
`ifdef VERILATOR
    always_ff @(posedge clk)
        if (!rst && PREFETCH && c_req && c_we) $fatal(1, "cache: writes are not supported with PREFETCH");
    initial if (PEEK && (WAYS != 1 || PREFETCH)) $fatal(1, "cache: PEEK needs WAYS = 1 and no PREFETCH");
`endif
endmodule
