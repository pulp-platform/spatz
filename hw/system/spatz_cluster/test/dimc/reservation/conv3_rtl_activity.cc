// Small waveform and counters from the passive SV bind, sampled before each edge.
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>

namespace sim { extern int TIME; }
static std::ofstream wave;
static uint64_t samples, compute, overlap, adds, words, writes, width_errors;
static std::array<unsigned, 12> previous{};
static bool first = true;
static const char *names[] = {"dimc_state", "dimc_busy", "dimc_row", "ipu_busy",
    "dimc_write_accept", "dimc_write_addr", "dimc_write_data_low32",
    "vadd_accept", "vadd_last", "vadd_vd", "vadd_sew", "compute_vadd_overlap"};
static const int widths[] = {3, 1, 5, 1, 1, 7, 32, 1, 1, 5, 3, 1};

void dimc_conv3_init() {
    wave.open("activity.vcd");
    if (!wave) { std::perror("activity.vcd"); std::exit(1); }
    // The host toggles clk once per TIME increment (one ns, two per cycle).
    wave << "$timescale 1ns $end\n$scope module Conv3_RTL $end\n";
    for (unsigned i = 0; i < previous.size(); ++i)
        wave << "$var wire " << widths[i] << ' ' << char('a'+i) << ' '
             << names[i] << " $end\n";
    wave << "$upscope $end\n$enddefinitions $end\n";
}

extern "C" void dimc_conv3_observe(unsigned hart, unsigned state, unsigned busy,
    unsigned row, unsigned ipu_busy, unsigned write_accept, unsigned write_addr,
    unsigned write_data, unsigned add_accept, unsigned add_last, unsigned add_vd,
    unsigned add_sew, unsigned ipus, unsigned fpus, unsigned vlen) {
    if (hart != 0) return;
    if (ipus != 4 || fpus != 1 || vlen != 1024) {
        std::fprintf(stderr, "Unexpected RTL configuration: IPU=%u FPU=%u VLEN=%u\n",
            ipus, fpus, vlen);
        std::exit(1);
    }
    ++samples;
    compute += state == 4;
    overlap += state == 4 && add_accept;
    words += add_accept;
    adds += add_accept && add_last;
    writes += write_accept;
    width_errors += add_accept && add_sew != 2;
    std::array<unsigned, 12> values = {state, busy, row, ipu_busy, write_accept,
        write_addr, write_data, add_accept, add_last, add_vd, add_sew,
        unsigned(state == 4 && add_accept)};
    if (first || values != previous) {
        wave << '#' << sim::TIME << '\n';
        for (unsigned i = 0; i < values.size(); ++i) if (first || values[i] != previous[i]) {
            if (widths[i] > 1) wave << 'b';
            for (int bit = widths[i]-1; bit >= 0; --bit) wave << ((values[i] >> bit) & 1);
            if (widths[i] > 1) wave << ' ';
            wave << char('a'+i) << '\n';
        }
        previous = values;
        first = false;
    }
}

void dimc_conv3_finish() {
    wave.close();
    std::fprintf(stderr, "RTL_ACTIVITY sampled_cycles=%llu dimc_compute_cycles=%llu "
        "compute_vadd_issue_overlap=%llu vadd_instructions=%llu vadd_words=%llu "
        "dimc_write_words=%llu width_errors=%llu\n",
        (unsigned long long)samples, (unsigned long long)compute,
        (unsigned long long)overlap, (unsigned long long)adds,
        (unsigned long long)words, (unsigned long long)writes,
        (unsigned long long)width_errors);
}
