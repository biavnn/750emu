// Stand-alone test of rtl/cache.sv as a read-only (instruction) cache.
//
// Drives random word reads at the core side (runs of sequential addresses and
// jumps, over a few lines and tags so that lines are evicted all the time),
// answers the memory side with random wait states, flushes at random, and
// checks every response against what memory holds at that address. Memory is
// a function of the address and of a version number that changes with every
// flush, so any wrong, stale or misplaced word shows: a request accepted in or
// after the cycle of a flush must return the contents as they are after it (one
// accepted earlier and still outstanding may return either).
//
// Build with a tiny cache to make collisions frequent, e.g.
//   -GSETS=8 -GWAYS=2 -GPREFETCH=1 -GPAIR=1 -GPAIR_JITTER=1   (make cachetest)
#include "Vcache.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>

static uint32_t rng_state = 0x12345678;
static uint32_t rnd() { rng_state ^= rng_state << 13; rng_state ^= rng_state >> 17; rng_state ^= rng_state << 5; return rng_state; }
static uint32_t mem32(uint32_t a, uint32_t ver) { uint32_t x = ((a >> 2) + ver * 0x10001u) * 2654435761u; x ^= x >> 15; return x * 2246822519u + 0x9E3779B9u; }
static bool mem_ok(uint32_t a, uint32_t got, uint32_t v0, uint32_t v1) { for (uint32_t v = v0; v <= v1; v++) if (got == mem32(a, v)) return true; return false; }

int main(int argc, char **argv) {
    auto *ctx = new VerilatedContext;
    ctx->commandArgs(argc, argv);
    auto *top = new Vcache{ctx};
    uint64_t cycles = 5000000;
    if (const char *m = ctx->commandArgsPlusMatch("cycles=")) if (*m) cycles = strtoull(strchr(m, '=') + 1, nullptr, 0);
    if (const char *m = ctx->commandArgsPlusMatch("seed="))   if (*m) rng_state = (uint32_t)strtoul(strchr(m, '=') + 1, nullptr, 0) * 2654435761u + 1;

    top->clk = 0; top->rst = 1; top->flush = 0; top->c_req = 0; top->c_we = 0; top->c_size = 2; top->c_wdata = 0;
    top->m_gnt = 0; top->m_rvalid = 0; top->m_rdata = 0;
    for (int i = 0; i < 4; i++) { top->clk = !top->clk; top->eval(); }
    top->rst = 0;

    bool c_out = false; uint32_t c_addr = 0, c_ver = 0;   // request outstanding at the core side, memory version when accepted
    uint32_t ver = 0;
    bool m_pend = false; uint32_t m_addr = 0; int m_wait = 0;
    uint32_t next_addr = 0x100;
    uint64_t n_resp = 0, n_two = 0, errors = 0;

    for (uint64_t cyc = 0; cyc < cycles && errors < 5; cyc++) {
        // memory side: response to the pending request, if its wait is over
        bool m_rv = m_pend && m_wait == 0;
        top->flush = (rnd() % 400) == 0;
        if (top->flush) ver++;
        top->m_rvalid = m_rv; top->m_rdata = m_rv ? mem32(m_addr, ver) : 0xDEADBEEF;
        top->c_req = 0;
        top->m_gnt = 0;
        top->eval();
        // core side: a new request may go out once the previous response is in (this cycle at the latest)
        bool c_rv = top->c_rvalid;
        if (c_rv) {
            if (!c_out) { printf("cycle %llu: response without a request\n", (unsigned long long)cyc); errors++; }
            n_resp++;
            if (!mem_ok(c_addr, top->c_rdata, c_ver, ver)) {
                printf("cycle %llu: read %08x gave %08x, expected %08x\n", (unsigned long long)cyc, c_addr, top->c_rdata, mem32(c_addr, ver));
                errors++;
            }
            if (top->c_rvalid2) {
                n_two++;
                if ((c_addr & 4) || !mem_ok(c_addr + 4, top->c_rdata2, c_ver, ver)) {
                    printf("cycle %llu: read %08x second word gave %08x, expected %08x\n", (unsigned long long)cyc, c_addr,
                           top->c_rdata2, mem32(c_addr + 4, ver));
                    errors++;
                }
                next_addr = c_addr + 8;
            } else next_addr = c_addr + 4;
        }
        bool can = !c_out || c_rv;
        bool want = can && (rnd() % 8) != 0;
        uint32_t a = next_addr;
        if (want && (rnd() % 6) == 0) a = ((rnd() % 6) << 8) | (rnd() & 0xFC);   // jump: 6 tags x 8 lines
        top->c_req = want; top->c_addr = a;
        top->eval();
        top->m_gnt = (!m_pend || m_rv) && (rnd() % 4) != 0;
        top->eval();
        bool c_take = want && top->c_gnt;
        bool m_take = top->m_req && top->m_gnt;
        uint32_t m_a = top->m_addr;
        if (top->m_req && top->m_we) { printf("cycle %llu: unexpected write to memory\n", (unsigned long long)cyc); errors++; }

        top->clk = 1; top->eval();
        top->clk = 0; top->eval();

        if (c_rv) c_out = false;
        if (c_take) { c_out = true; c_addr = a; c_ver = ver; }
        if (m_rv) m_pend = false; else if (m_pend && m_wait > 0) m_wait--;
        if (m_take) { m_pend = true; m_addr = m_a; m_wait = (rnd() % 3 == 0) ? (int)(rnd() % 3) : 0; }
    }
    printf("cache test: %llu responses (%llu with a second word), %llu errors\n",
           (unsigned long long)n_resp, (unsigned long long)n_two, (unsigned long long)errors);
    top->final();
    return errors ? 1 : 0;
}
