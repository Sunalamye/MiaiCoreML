// Derived from Mikiri v2613. Copyright (c) 2026 nanomena. MIT, see licenses/Mikiri-MIT.txt.
#pragma once

#include "mikiri/core/json_lite.hpp"
#include "mikiri/riichi/dp_distance.hpp"
#include "mikiri/riichi/table_state.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace miai_projection::riichi {

std::array<int32_t, 4> bot_weights(int32_t players, const std::string& id);

struct ProjectionConfig {
    int32_t seat;
    bool east_only;
    std::string bot;
};

class MjaiProjector {
public:
    MjaiProjector(int32_t players, const ProjectionConfig& cfg);
    const RiichiTableState& state() const { return state_; }
    int32_t seat() const { return cfg_.seat; }
    bool apply(const JsonValue& ev, bool& reset);
    void project_current(int16_t* out_cells, uint8_t* out_mask);
    std::string decision_json(const uint8_t* mask) const;

protected:
    struct DistanceCacheKey {
        std::array<int32_t, 34> hand34{};
        std::array<uint16_t, 4> melds{65535, 65535, 65535, 65535};
        int32_t meld_count = 0;
        int32_t seat_wind = 0;
        int32_t round_wind = 0;
        int32_t kita_count = 0;
        bool is_3p = false;

        bool operator==(const DistanceCacheKey& other) const {
            return meld_count == other.meld_count &&
                   seat_wind == other.seat_wind &&
                   round_wind == other.round_wind &&
                   kita_count == other.kita_count &&
                   is_3p == other.is_3p &&
                   melds == other.melds &&
                   hand34 == other.hand34;
        }
    };

    struct DistanceCacheSlot {
        DistanceCacheKey key{};
        PrivateDistanceResult result{};
        bool valid = false;
    };

    RiichiTableState initial_state(int32_t players) const;
    const PrivateDistanceResult& ensure_distances();
    void invalidate_distances() { active_dist_slot_ = -1; }
    void clear_distance_cache() {
        active_dist_slot_ = -1;
        dist_cache_[0].valid = false;
        dist_cache_[1].valid = false;
    }
    void apply_event_to_state(const JsonValue& ev, RiichiTableState& st, bool& reset_ring, bool& emit_frame) const;
    std::string action_to_mjai_json(int32_t action_id, const RiichiTableState& st, bool for_live_reply) const;

    ProjectionConfig cfg_;
    std::array<int32_t, 4> weights_;
    RiichiTableState state_;
    std::array<DistanceCacheSlot, 2> dist_cache_{};
    int32_t active_dist_slot_ = -1;
};

}  // namespace miai_projection::riichi
