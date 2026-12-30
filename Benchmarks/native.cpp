// Standalone reference benchmark, linked only against a separate Mikiri v2613 checkout.
// Never linked by SwiftPM or included in an application.
#include "mikiri/core/c_api.h"
#include "Footprint.h"
#include <chrono>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <vector>

static void require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

int main(int argc, char** argv) try {
    require(argc == 4, "usage: native weights.safetensors frames.in expected.out");
    auto model = std::unique_ptr<mikiri_model_t, decltype(&mikiri_model_destroy)>(
        mikiri_model_load_file(argv[1]), &mikiri_model_destroy);
    require(model != nullptr, "model load failed");
    mikiri_model_info_t info{};
    require(mikiri_model_info(model.get(), &info) == 0, "model info");
    auto ring = std::unique_ptr<mikiri_ring_t, decltype(&mikiri_ring_destroy)>(
        mikiri_ring_create(model.get()), &mikiri_ring_destroy);
    auto ws = std::unique_ptr<mikiri_workspace_t, decltype(&mikiri_workspace_destroy)>(
        mikiri_workspace_create(), &mikiri_workspace_destroy);
    require(ring && ws, "workspace");
    std::ifstream inputs(argv[2], std::ios::binary);
    std::ifstream refs(argv[3], std::ios::binary);
    require(inputs.good() && refs.good(), "missing reference data");
    std::vector<int32_t> raw(info.keys * info.slots);
    std::vector<int16_t> cells(raw.size());
    std::vector<uint8_t> legal(info.actions);
    const auto a = info.actions;
    const auto d = 2*a + a*info.ending_classes;
    const auto v = d + info.physical_tiles*info.opponents*info.tile_danger_classes;
    std::vector<float> out(v + info.value_bins + 1), expected(out.size());
    std::vector<int64_t> ns;
    for (int pass = 0; pass < 2; ++pass) {
        inputs.clear();
        inputs.seekg(0);
        for (int i = 0; pass == 1 || i < 8; ++i) {
            if (inputs.peek() == EOF) break;
            uint32_t position;
            inputs.read(reinterpret_cast<char*>(&position), sizeof(position));
            inputs.read(reinterpret_cast<char*>(raw.data()), raw.size() * sizeof(int32_t));
            inputs.read(reinterpret_cast<char*>(legal.data()), legal.size());
            require(inputs.good(), "short frame");
            for (size_t k = 0; k < raw.size(); ++k) cells[k] = static_cast<int16_t>(raw[k]);
            if (!position) mikiri_ring_reset(ring.get());
            require(mikiri_ring_position(ring.get()) == position, "ring position");
            const auto start = std::chrono::steady_clock::now();
            const auto code = mikiri_advance_v2(
                model.get(), ring.get(), ws.get(), cells.data(), legal.data(), 1, 1,
                out.data(), out.data()+a, out.data()+2*a, out.data()+d, out.data()+v, &out.back());
            const auto elapsed = std::chrono::steady_clock::now() - start;
            require(code == 0, "advance");
            if (pass == 0) continue;
            ns.push_back(std::chrono::duration_cast<std::chrono::nanoseconds>(elapsed).count());
            const auto bytes = out.size() * sizeof(float);
            refs.read(reinterpret_cast<char*>(expected.data()), bytes);
            require(refs.good() && std::memcmp(expected.data(), out.data(), bytes) == 0, "reference mismatch");
        }
    }
    require(!ns.empty() && refs.peek() == EOF, "reference count");
    MiaiUsage usage{};
    require(miai_usage(&usage) == 0, "memory footprint");
    std::cout << "{\"peakBytes\":" << usage.peakBytes << ",\"elapsedNS\":[";
    for (size_t i = 0; i < ns.size(); ++i) std::cout << (i == 0 ? "" : ",") << ns[i];
    std::cout << "]}\n";
    return 0;
} catch (const std::exception& e) {
    std::cerr << e.what() << '\n';
    return 1;
}
