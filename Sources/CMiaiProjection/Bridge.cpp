#include "CMiaiProjection.h"
#include "mikiri/riichi/mjai_session.hpp"

using namespace miai_projection::riichi;

struct MiaiProjector {
    MjaiProjector projector;
    std::string json;
};

MiaiProjector *miai_create(int32_t players, int32_t seat, int32_t east, const char *bot) {
    if (!bot) return nullptr;
    try {
        return new MiaiProjector{MjaiProjector(players, {seat, east != 0, bot}), {}};
    } catch (...) { return nullptr; }
}

void miai_destroy(MiaiProjector *p) { delete p; }

int miai_project(MiaiProjector *p, const char *event, int16_t *cells, size_t size,
                 uint8_t *mask, size_t count, const char **choices) {
    if (!p || !event || !cells || !mask || !choices) return -1;
    *choices = nullptr;
    const auto &state = p->projector.state();
    if (size != static_cast<size_t>(state.keys() * state.slots()) ||
        count != static_cast<size_t>(state.actions())) return -1;
    try {
        bool reset = false;
        const bool emit = p->projector.apply(miai_projection::parse_json(event), reset);
        if (state.viewer_hand_incomplete) return -1;
        if (!emit) return 0;
        p->projector.project_current(cells, mask);
        p->json = p->projector.decision_json(mask);
        *choices = p->json.c_str();
        return 1;
    } catch (...) { return -1; }
}
