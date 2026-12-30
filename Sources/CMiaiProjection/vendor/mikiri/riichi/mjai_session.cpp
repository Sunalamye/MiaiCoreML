// Derived from Mikiri v2613. Copyright (c) 2026 nanomena. MIT, see licenses/Mikiri-MIT.txt.
#include "mikiri/riichi/mjai_session.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <sstream>
#include <stdexcept>

namespace miai_projection::riichi {
namespace {

inline int32_t parse_wind_char(std::string_view w) {
    if (w == "E") return 0;
    if (w == "S") return 1;
    if (w == "W") return 2;
    if (w == "N") return 3;
    throw std::runtime_error("miai_projection::riichi: invalid bakaze wind '" + std::string(w) + "'");
}

inline int32_t require_seat(int32_t s, int32_t players, const char* field) {
    if (s < 0 || s >= players) {
        throw std::runtime_error(std::string("miai_projection::riichi: ") + field + " seat out of range");
    }
    return s;
}

int32_t parse_ryukyoku_reason(std::string_view reason) {
    if (reason == "nagashi_mangan" || reason == "nagashimangan" || reason == "nagashi") return END_NAGASHI;
    if (reason == "suucha_riichi" || reason == "four_riichis") return END_FOUR_RIICHIS;
    if (reason == "sanchahou" || reason == "sanchaho" || reason == "three_rons") return END_THREE_RONS;
    if (reason == "suukaikan" || reason == "suukansanra" || reason == "four_kans") return END_FOUR_KANS;
    if (reason == "suufon_renda" || reason == "sufuurenta" || reason == "four_winds") return END_FOUR_WINDS;
    if (reason == "kyuushu_kyuuhai" || reason == "kyushu_kyuhai" || reason == "kyuushu") return END_KYUUSHU;
    return END_EXHAUSTIVE;
}

uint64_t filter_wait_mask_for_seat(
    uint64_t raw_waits, const int32_t hand34[34], const SeatState& seat, bool is_3p
) {
    if (raw_waits == 0) return 0;
    if (seat.meld_count == 0 && (!is_3p || seat.kita_count <= 0)) return raw_waits;
    int32_t owned[34] = {};
    for (int32_t m = 0; m < seat.meld_count; ++m) {
        const MeldRecord& mr = seat.melds[m];
        if (!mr.active) continue;
        if (mr.is_chi) {
            for (int32_t off = 0; off < 3; ++off) ++owned[mr.chi_low_type + off];
        } else if (mr.target_type >= 0 && mr.target_type < 34) {
            owned[mr.target_type] += mr.is_kan ? 4 : 3;
        }
    }
    if (is_3p) {
        owned[30] += std::max(seat.kita_count, 0);
    }
    uint64_t filtered = 0;
    for (int32_t t = 0; t < 34; ++t) {
        if (((raw_waits >> t) & 1ull) && (hand34[t] + owned[t] < 4)) {
            filtered |= (uint64_t(1) << t);
        }
    }
    return filtered;
}

uint64_t compute_seat_waits_current(const SeatState& seat, bool is_3p) {
    int32_t h34[34] = {};
    seat.fill_hand34(h34);
    return filter_wait_mask_for_seat(compute_wait_mask(h34, is_3p), h34, seat, is_3p);
}

int32_t viewer_best_claim_priority(const RiichiTableState& st, int32_t viewer, uint64_t waits_current) {
    if (st.phase != PHASE_CLAIM_DISCARD && st.phase != PHASE_CLAIM_AFTER_KAN &&
        st.phase != PHASE_CLAIM_AFTER_KITA) {
        return 0;
    }
    if (st.claim_from == viewer || st.claim_tile < 0) return 0;
    const int32_t ct = tile37_to_type(st.claim_tile);
    if (ct < 0) return 0;
    const SeatState& vs = st.seats[viewer];
    const bool furiten = st.claim_viewer_was_furiten;
    if (!furiten && ((waits_current >> ct) & 1ull) && has_valid_yaku(st, viewer, ct, false)) return 3;  // RON
    if (st.phase == PHASE_CLAIM_DISCARD && !vs.riichi && !vs.riichi_declared && st.live_wall > 0) {
        int32_t h34[34] = {};
        vs.fill_hand34(h34);
        if (h34[ct] >= 2) return 2;  // PON / OPEN_KAN
        if (!st.is_3p() && ((st.claim_from + 1) % st.players == viewer) && ct < 27) {
            const int32_t rank = ct % 9;
            const int32_t base = (ct / 9) * 9;
            auto has_pair = [&](int32_t r1, int32_t r2) {
                return r1 >= 0 && r2 <= 8 && h34[base + r1] > 0 && h34[base + r2] > 0;
            };
            if (has_pair(rank + 1, rank + 2) || has_pair(rank - 1, rank + 1) || has_pair(rank - 2, rank - 1)) {
                return 1;  // CHI
            }
        }
    }
    return 0;
}

inline uint16_t pack_meld(int32_t action, int32_t target, int32_t src_rel) {
    return static_cast<uint16_t>((action & 127) | ((target & 63) << 7) | ((src_rel & 3) << 13));
}

std::string json_escape(std::string_view s) {
    std::string out;
    out.reserve(s.size() + 2);
    out.push_back('"');
    for (char c : s) {
        if (c == '"' || c == '\\') {
            out.push_back('\\');
            out.push_back(c);
        } else {
            out.push_back(c);
        }
    }
    out.push_back('"');
    return out;
}

void apply_terminal_settlement(const JsonValue& ev, RiichiTableState& st) {
    const int32_t P = st.players;
    if (ev.has("scores") && ev.at("scores").is_array()) {
        const auto& sc = ev.at("scores").as_array("scores");
        if (static_cast<int32_t>(sc.size()) >= P) {
            for (int32_t s = 0; s < P; ++s) {
                st.seats[s].score = sc[static_cast<size_t>(s)].as_i32("scores[]") / 100;
            }
            return;
        }
    }
    if (ev.has("deltas") && ev.at("deltas").is_array()) {
        const auto& dl = ev.at("deltas").as_array("deltas");
        if (static_cast<int32_t>(dl.size()) >= P) {
            for (int32_t s = 0; s < P; ++s) {
                st.seats[s].score += dl[static_cast<size_t>(s)].as_i32("deltas[]") / 100;
            }
        }
    }
}

void remove_tile_from_hand(SeatState& seat, int32_t t37) {
    if (t37 < 0 || t37 >= 37) return;
    if (seat.hand37[t37] > 0) --seat.hand37[t37];
}

void update_discard_furiten(SeatState& seat, uint64_t waits_current) {
    if (waits_current == 0) {
        seat.furiten_by_discard = false;
        return;
    }
    uint64_t seen = 0;
    for (int32_t i = 0; i < seat.river_count; ++i) {
        const int32_t tt = tile37_to_type(seat.river[i].tile37);
        if (tt >= 0) seen |= (uint64_t(1) << tt);
    }
    seat.furiten_by_discard = ((waits_current & seen) != 0);
}

}  // namespace

MjaiProjector::MjaiProjector(int32_t players, const ProjectionConfig& cfg) : cfg_(cfg) {
    if ((players != 3 && players != 4) || cfg_.seat < 0 || cfg_.seat >= players) {
        throw std::runtime_error("miai_projection::riichi: viewer seat out of range for table");
    }
    weights_ = bot_weights(players, cfg.bot);
    state_ = initial_state(players);
}

RiichiTableState MjaiProjector::initial_state(int32_t P) const {
    RiichiTableState state;
    state.players = P;
    state.east_only = cfg_.east_only;
    state.live_wall = (P == 3) ? 55 : 70;
    for (int32_t s = 0; s < P; ++s) {
        state.seats[s].init_wind = s;
        state.seats[s].seat_wind = s;
        state.seats[s].score = (P == 3) ? 350 : 250;
        state.seats[s].reward = weights_;
    }
    return state;
}

const PrivateDistanceResult& MjaiProjector::ensure_distances() {
    if (active_dist_slot_ >= 0) {
        return dist_cache_[static_cast<size_t>(active_dist_slot_)].result;
    }
    const SeatState& vs = state_.seats[cfg_.seat];
    DistanceCacheKey key{};
    vs.fill_hand34(key.hand34.data());
    for (int32_t m = 0; m < vs.meld_count; ++m) key.melds[m] = vs.melds[m].packed;
    key.meld_count = vs.meld_count;
    key.seat_wind = vs.seat_wind;
    key.round_wind = state_.round_wind;
    key.kita_count = vs.kita_count;
    key.is_3p = state_.is_3p();

    int32_t hand_size = 0;
    for (int32_t c : key.hand34) hand_size += c;
    const int32_t slot = (hand_size % 3 == 2) ? 1 : 0;
    DistanceCacheSlot& entry = dist_cache_[static_cast<size_t>(slot)];
    if (!entry.valid || !(entry.key == key)) {
        entry.result = compute_private_distances(
            key.hand34.data(), key.melds.data(), key.meld_count,
            key.seat_wind, key.round_wind, key.is_3p, key.kita_count);
        entry.key = key;
        entry.valid = true;
    }
    active_dist_slot_ = slot;
    return entry.result;
}

void MjaiProjector::project_current(int16_t* out_cells, uint8_t* out_mask) {
    const auto& dist = ensure_distances();
    if (out_cells) project_actor_observation(state_, cfg_.seat, dist, out_cells);
    if (out_mask) compute_legal_mask(state_, cfg_.seat, dist, out_mask);
}

bool MjaiProjector::apply(const JsonValue& ev, bool& reset_ring) {
    bool emit_frame = false;
    apply_event_to_state(ev, state_, reset_ring, emit_frame);
    const auto& type = ev.at("type").as_string();
    if (reset_ring) {
        clear_distance_cache();
    } else if (((type == "hora" || type == "ryukyoku") && ev.has("tehais")) ||
               (ev.has("actor") && !ev.at("actor").is_null() && ev.at("actor").as_i32() == cfg_.seat &&
                (type == "tsumo" || type == "dahai" || type == "chi" || type == "pon" ||
                 type == "daiminkan" || type == "ankan" || type == "kakan" || type == "kita"))) {
        invalidate_distances();
    }
    return emit_frame && !state_.viewer_hand_incomplete;
}

void MjaiProjector::apply_event_to_state(
    const JsonValue& ev, RiichiTableState& st, bool& reset_ring, bool& emit_frame
) const {
    reset_ring = false;
    emit_frame = false;
    const std::string& type = ev.at("type").as_string("mjai.type");
    const int32_t P = st.players;

    if (type == "start_game") {
        st = initial_state(P);
        reset_ring = true;
        return;
    }
    if (type == "end_game" || type == "end_kyoku") {
        return;
    }

    if (type == "start_kyoku") {
        reset_ring = true;
        st.round_wind = parse_wind_char(ev.at("bakaze").as_string("bakaze"));
        st.dealer = require_seat(ev.at("oya").as_i32("oya"), P, "oya");
        const int32_t kyoku = ev.at("kyoku").as_i32("kyoku");
        if (kyoku < 1) throw std::runtime_error("miai_projection::riichi: kyoku must be >= 1");
        st.round_num = kyoku - 1;
        st.honba = std::max(0, ev.at("honba").as_i32("honba"));
        st.kyotaku = std::max(0, ev.at("kyotaku").as_i32("kyotaku"));
        st.live_wall = (P == 3) ? 55 : 70;
        st.phase = PHASE_TURN;
        st.focus = st.dealer;
        st.turn_kind = TURN_NONE;
        st.ended = END_NONE;
        st.is_haitei = false;
        st.first_turn_uninterrupted = true;
        st.next_tsumo_is_rinshan = false;
        st.last_draw = -1;
        st.claim_tile = -1;
        st.claim_from = -1;
        st.won_tile = -1;
        st.hide_pending_kan_dora = false;
        st.viewer_hand_incomplete = false;
        st.dora_count = 1;
        st.dora_indicators = {-1, -1, -1, -1, -1};
        st.dora_indicators[0] = parse_mjai_tile(ev.at("dora_marker").as_string("dora_marker"));

        const auto& scores = ev.at("scores").as_array("scores");
        const auto& tehais = ev.at("tehais").as_array("tehais");
        if (static_cast<int32_t>(scores.size()) < P || static_cast<int32_t>(tehais.size()) < P) {
            throw std::runtime_error("miai_projection::riichi: scores/tehais length smaller than player count");
        }
        const int32_t first_dealer = ((st.dealer - (kyoku - 1)) % P + P) % P;
        for (int32_t s = 0; s < P; ++s) {
            SeatState& seat = st.seats[s];
            seat.init_wind = (s - first_dealer + P) % P;
            seat.seat_wind = (s - st.dealer + P) % P;
            seat.score = scores[static_cast<size_t>(s)].as_i32("scores[]") / 100;
            seat.riichi = false;
            seat.riichi_declared = false;
            seat.double_riichi = false;
            seat.double_riichi_pending = false;
            seat.ippatsu = false;
            seat.concealed = true;
            seat.furiten_by_discard = false;
            seat.furiten_by_pass = false;
            seat.nagashi_possible = true;
            seat.shown = false;
            seat.kita_count = 0;
            seat.hand37.fill(0);
            seat.meld_count = 0;
            for (auto& m : seat.melds) m = MeldRecord{};
            seat.river_count = 0;
            seat.passed.fill(false);
            seat.after_riichi.fill(false);
            seat.since_discard.fill(false);
            seat.reward = weights_;
            for (const auto& tv : tehais[static_cast<size_t>(s)].as_array("tehais[]")) {
                const int32_t t37 = parse_mjai_tile(tv.as_string("tehai"));
                if (t37 >= 0) {
                    ++seat.hand37[t37];
                } else if (s == cfg_.seat) {
                    st.viewer_hand_incomplete = true;
                }
            }
        }
        return;
    }

    if (type == "dora") {
        if (st.dora_count < 5) {
            st.dora_indicators[st.dora_count++] = parse_mjai_tile(ev.at("dora_marker").as_string("dora_marker"));
        }
        st.hide_pending_kan_dora = false;
        return;
    }

    if (type == "reach_accepted") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        st.seats[actor].riichi = true;
        st.seats[actor].riichi_declared = false;
        st.seats[actor].double_riichi = st.seats[actor].double_riichi_pending;
        st.seats[actor].double_riichi_pending = false;
        st.seats[actor].ippatsu = true;
        st.seats[actor].score -= 10;
        ++st.kyotaku;
        return;
    }

    // Record viewer pass / temporary pass furiten when a claim window closes.
    if (st.phase == PHASE_CLAIM_DISCARD || st.phase == PHASE_CLAIM_AFTER_KAN ||
        st.phase == PHASE_CLAIM_AFTER_KITA) {
        const bool closing = (type == "tsumo" || type == "chi" || type == "pon" ||
                              type == "daiminkan" || type == "hora" || type == "ryukyoku");
        if (closing && st.claim_tile >= 0 && st.claim_from != cfg_.seat) {
            int32_t carried_prio = 0;
            int32_t event_actor = (ev.has("actor") && !ev.at("actor").is_null()) ? ev.at("actor").as_i32("actor") : -1;
            if (type == "hora") carried_prio = 3;
            else if (type == "pon" || type == "daiminkan") carried_prio = 2;
            else if (type == "chi") carried_prio = 1;

            const bool viewer_acted = (event_actor == cfg_.seat) &&
                (type == "hora" || type == "chi" || type == "pon" || type == "daiminkan");
            if (!viewer_acted) {
                const SeatState& vs = st.seats[cfg_.seat];
                const uint64_t waits_current = st.claim_viewer_was_furiten
                    ? 0ull
                    : compute_seat_waits_current(vs, st.is_3p());
                const int32_t best_prio = viewer_best_claim_priority(st, cfg_.seat, waits_current);
                const int32_t ct = tile37_to_type(st.claim_tile);
                if (best_prio == 3) {
                    st.seats[cfg_.seat].furiten_by_pass = true;
                }
                if (best_prio > 0 && best_prio >= carried_prio && ct >= 0 && type != "ryukyoku") {
                    st.seats[cfg_.seat].passed[ct] = true;
                }
            }
        }
    }

    if (type == "tsumo") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        const int32_t t37 = parse_mjai_tile(ev.at("pai").as_string("pai"));
        const bool was_rinshan = st.next_tsumo_is_rinshan;
        if (st.phase == PHASE_CLAIM_AFTER_KITA || st.phase == PHASE_CLAIM_AFTER_KAN) {
            for (int32_t s = 0; s < P; ++s) st.seats[s].ippatsu = false;
            st.first_turn_uninterrupted = false;
        }
        if (st.live_wall > 0) --st.live_wall;
        st.is_haitei = !was_rinshan && (st.live_wall == 0);
        st.phase = PHASE_TURN;
        st.focus = actor;
        st.claim_tile = -1;
        st.claim_from = -1;
        st.hide_pending_kan_dora = false;
        st.last_draw = t37;
        if (actor == cfg_.seat) {
            if (t37 >= 0) {
                ++st.seats[actor].hand37[t37];
            } else {
                st.viewer_hand_incomplete = true;
            }
        }
        st.seats[actor].passed.fill(false);
        if (!st.seats[actor].riichi && !st.seats[actor].riichi_declared) {
            st.seats[actor].furiten_by_pass = false;
        }
        st.turn_kind = was_rinshan ? TURN_RINSHAN : TURN_DRAW;
        st.next_tsumo_is_rinshan = false;
        emit_frame = true;
        return;
    }

    if (type == "reach") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        st.seats[actor].riichi_declared = true;
        st.seats[actor].double_riichi_pending = (st.first_turn_uninterrupted && st.seats[actor].river_count == 0);
        // Under atomic riichi, `reach` does NOT emit a separate decision frame; the subsequent dahai closes the turn.
        return;
    }

    if (type == "dahai") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        const int32_t t37 = parse_mjai_tile(ev.at("pai").as_string("pai"));
        const bool tsumogiri = ev.at("tsumogiri").as_bool("tsumogiri");
        SeatState& seat = st.seats[actor];
        const int32_t tt = tile37_to_type(t37);
        if (actor == cfg_.seat) remove_tile_from_hand(seat, t37);
        const bool is_riichi_decl = seat.riichi_declared && !seat.riichi;
        if (seat.river_count < 32) {
            seat.river[seat.river_count++] = RiverEntry{t37, tsumogiri, is_riichi_decl, false};
        }
        if (tt >= 0 && !(tt >= 27 || tt % 9 == 0 || tt % 9 == 8)) {
            seat.nagashi_possible = false;
        }
        seat.ippatsu = false;
        seat.since_discard.fill(false);
        if (tt >= 0) {
            for (int32_t s = 0; s < P; ++s) {
                if (st.seats[s].riichi || st.seats[s].riichi_declared) {
                    st.seats[s].after_riichi[tt] = true;
                }
                if (s != actor) {
                    st.seats[s].since_discard[tt] = true;
                }
            }
        }
        if (seat.river_count >= 1 && actor == (st.dealer + P - 1) % P) {
            st.first_turn_uninterrupted = false;
        }
        st.phase = PHASE_CLAIM_DISCARD;
        st.focus = actor;
        st.claim_tile = t37;
        st.claim_from = actor;
        st.last_draw = -1;
        st.turn_kind = TURN_NONE;
        st.next_tsumo_is_rinshan = false;
        st.claim_viewer_was_furiten =
            st.seats[cfg_.seat].furiten_by_discard || st.seats[cfg_.seat].furiten_by_pass;
        if (actor == cfg_.seat) {
            update_discard_furiten(seat, compute_seat_waits_current(seat, st.is_3p()));
        } else if (tt >= 0) {
            // Only mark furiten_by_pass immediately when viewer completes without a legal RON window
            // (e.g. no yaku); if a legal RON window is open, furiten_by_pass is set when passing it.
            const SeatState& vs = st.seats[cfg_.seat];
            int32_t h34[34] = {};
            vs.fill_hand34(h34);
            const uint64_t waits = compute_wait_mask(h34, st.is_3p());
            if ((waits >> tt) & 1ull) {
                const uint64_t waits_current = filter_wait_mask_for_seat(waits, h34, vs, st.is_3p());
                if (viewer_best_claim_priority(st, cfg_.seat, waits_current) != 3) {
                    st.seats[cfg_.seat].furiten_by_pass = true;
                }
            }
        }
        emit_frame = true;
        return;
    }

    if (type == "chi" || type == "pon" || type == "daiminkan") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        const int32_t target = require_seat(ev.at("target").as_i32("target"), P, "target");
        const int32_t t37 = parse_mjai_tile(ev.at("pai").as_string("pai"));
        if (t37 < 0) {
            throw std::runtime_error("miai_projection::riichi: call pai must be a known tile");
        }
        const auto& consumed = ev.at("consumed").as_array("consumed");
        const size_t expected_consumed = (type == "daiminkan") ? 3u : 2u;
        if (consumed.size() != expected_consumed) {
            throw std::runtime_error("miai_projection::riichi: invalid consumed tile count for " + type);
        }
        std::array<int32_t, 3> consumed_t37{};
        const int32_t target_type = tile37_to_type(t37);
        bool has_red = tile37_is_red(t37);
        int32_t min_type = target_type;
        int32_t max_type = target_type;
        for (size_t ci = 0; ci < consumed.size(); ++ci) {
            const int32_t c37 = parse_mjai_tile(consumed[ci].as_string("consumed[]"));
            if (c37 < 0) {
                throw std::runtime_error("miai_projection::riichi: consumed call tile must be known");
            }
            consumed_t37[ci] = c37;
            has_red |= tile37_is_red(c37);
            const int32_t ct = tile37_to_type(c37);
            min_type = std::min(min_type, ct);
            max_type = std::max(max_type, ct);
        }
        if (type == "chi") {
            const int32_t c0 = tile37_to_type(consumed_t37[0]);
            const int32_t c1 = tile37_to_type(consumed_t37[1]);
            const bool valid_seq =
                min_type >= 0 && max_type < 27 && (min_type / 9 == max_type / 9) &&
                (max_type - min_type == 2) && (c0 != c1) && (c0 != target_type) && (c1 != target_type);
            if (!valid_seq) {
                throw std::runtime_error("miai_projection::riichi: chi tiles must form a valid consecutive suit sequence");
            }
        } else {
            for (size_t ci = 0; ci < consumed.size(); ++ci) {
                if (tile37_to_type(consumed_t37[ci]) != target_type) {
                    throw std::runtime_error("miai_projection::riichi: " + type + " tiles must share the same tile type");
                }
            }
        }

        st.first_turn_uninterrupted = false;
        for (int32_t s = 0; s < P; ++s) st.seats[s].ippatsu = false;

        // Mark discarded tile in target's river as called away.
        SeatState& tseat = st.seats[target];
        if (tseat.river_count > 0) {
            tseat.river[tseat.river_count - 1].called_away = true;
            tseat.nagashi_possible = false;
        }

        SeatState& seat = st.seats[actor];
        seat.concealed = false;
        if (!seat.riichi && !seat.riichi_declared) {
            seat.furiten_by_pass = false;
        }
        if (actor == cfg_.seat) {
            for (size_t ci = 0; ci < consumed.size(); ++ci) {
                remove_tile_from_hand(seat, consumed_t37[ci]);
            }
        }
        if (seat.meld_count < 4) {
            MeldRecord& mr = seat.melds[seat.meld_count++];
            mr.active = true;
            mr.target_type = target_type;
            mr.target_is_red = tile37_is_red(t37);
            mr.contains_red = has_red;
            mr.from_relative = (target - actor + P) % P;
            if (type == "chi") {
                mr.is_chi = true;
                mr.chi_low_type = min_type;
                const int32_t offset = mr.target_type - min_type;  // 0=low, 1=mid, 2=high
                const int32_t m_act = 78 + offset * 2 + (has_red ? 1 : 0);
                mr.packed = pack_meld(m_act, mr.target_type, mr.from_relative);
            } else if (type == "pon") {
                mr.is_pon = true;
                mr.packed = pack_meld(has_red ? 76 : 75, mr.target_type, mr.from_relative);
            } else {
                mr.is_kan = true;
                mr.packed = pack_meld(77, mr.target_type, mr.from_relative);
            }
        }
        st.claim_tile = -1;
        st.claim_from = -1;
        st.last_draw = -1;
        st.focus = actor;
        if (type == "daiminkan") {
            st.phase = PHASE_TURN;
            st.turn_kind = TURN_NONE;
            st.next_tsumo_is_rinshan = true;
            // Rinshan tsumo follows immediately.
        } else {
            st.phase = PHASE_TURN;
            st.turn_kind = TURN_CALL;
            st.next_tsumo_is_rinshan = false;
            emit_frame = true;
        }
        return;
    }

    if (type == "ankan" || type == "kakan") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        int32_t k_t37 = -1;
        bool has_red = false;
        std::array<int32_t, 4> ankan_t37{};
        if (type == "ankan") {
            const auto& consumed = ev.at("consumed").as_array("consumed");
            if (consumed.size() != 4u) {
                throw std::runtime_error("miai_projection::riichi: ankan requires 4 consumed tiles");
            }
            int32_t first_tt = -1;
            for (size_t ci = 0; ci < 4u; ++ci) {
                const int32_t c37 = parse_mjai_tile(consumed[ci].as_string("consumed[]"));
                if (c37 < 0) {
                    throw std::runtime_error("miai_projection::riichi: ankan consumed tile must be known");
                }
                const int32_t ct = tile37_to_type(c37);
                if (ci == 0) first_tt = ct;
                else if (ct != first_tt) {
                    throw std::runtime_error("miai_projection::riichi: ankan tiles must share the same tile type");
                }
                ankan_t37[ci] = c37;
                k_t37 = c37;
                has_red |= tile37_is_red(c37);
            }
        } else {
            k_t37 = parse_mjai_tile(ev.at("pai").as_string("pai"));
            if (k_t37 < 0) {
                throw std::runtime_error("miai_projection::riichi: kakan pai must be a known tile");
            }
        }

        SeatState& seat = st.seats[actor];
        const int32_t tt = tile37_to_type(k_t37);
        if (type == "ankan") {
            if (actor == cfg_.seat) {
                for (int32_t c37 : ankan_t37) remove_tile_from_hand(seat, c37);
            }
            if (seat.meld_count < 4) {
                MeldRecord& mr = seat.melds[seat.meld_count++];
                mr.active = true;
                mr.is_kan = true;
                mr.is_closed_kan = true;
                mr.contains_red = has_red;
                mr.target_type = tt;
                mr.from_relative = 0;
                mr.packed = pack_meld(37 + tt, tt, 0);
            }
        } else {
            if (actor == cfg_.seat) remove_tile_from_hand(seat, k_t37);
            for (int32_t m = 0; m < seat.meld_count; ++m) {
                MeldRecord& mr = seat.melds[m];
                if (mr.active && mr.is_pon && mr.target_type == tt) {
                    const bool pon_had_hand_red = mr.contains_red && !mr.target_is_red;
                    mr.is_pon = false;
                    mr.is_kan = true;
                    mr.is_added_kan = true;
                    mr.hand_red = pon_had_hand_red || tile37_is_red(k_t37);
                    mr.contains_red |= tile37_is_red(k_t37);
                    mr.packed = pack_meld(37 + tt, tt, mr.from_relative);
                    break;
                }
            }
        }
        st.phase = PHASE_CLAIM_AFTER_KAN;
        st.focus = actor;
        st.claim_tile = k_t37;
        st.claim_from = actor;
        st.last_draw = -1;
        st.turn_kind = TURN_NONE;
        st.next_tsumo_is_rinshan = true;
        st.claim_viewer_was_furiten =
            st.seats[cfg_.seat].furiten_by_discard || st.seats[cfg_.seat].furiten_by_pass;
        emit_frame = true;
        return;
    }

    if (type == "kita") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        SeatState& seat = st.seats[actor];
        ++seat.kita_count;
        if (actor == cfg_.seat) remove_tile_from_hand(seat, 30);
        for (int32_t s = 0; s < P; ++s) {
            if (s != actor) {
                if (st.seats[s].riichi || st.seats[s].riichi_declared) {
                    st.seats[s].after_riichi[30] = true;
                }
                st.seats[s].since_discard[30] = true;
            }
        }
        st.phase = PHASE_CLAIM_AFTER_KITA;
        st.focus = actor;
        st.claim_tile = 30;
        st.claim_from = actor;
        st.last_draw = -1;
        st.turn_kind = TURN_NONE;
        st.next_tsumo_is_rinshan = true;
        st.claim_viewer_was_furiten =
            st.seats[cfg_.seat].furiten_by_discard || st.seats[cfg_.seat].furiten_by_pass;
        if (actor != cfg_.seat) {
            const SeatState& vs = st.seats[cfg_.seat];
            int32_t h34[34] = {};
            vs.fill_hand34(h34);
            const uint64_t waits = compute_wait_mask(h34, true);
            if ((waits >> 30) & 1ull) {
                const uint64_t waits_current = filter_wait_mask_for_seat(waits, h34, vs, true);
                if (viewer_best_claim_priority(st, cfg_.seat, waits_current) != 3) {
                    st.seats[cfg_.seat].furiten_by_pass = true;
                }
            }
        }
        emit_frame = true;
        return;
    }

    if (type == "hora") {
        const int32_t actor = require_seat(ev.at("actor").as_i32("actor"), P, "actor");
        const int32_t target = require_seat(ev.at("target").as_i32("target"), P, "target");
        st.phase = PHASE_HAND_END;
        st.ended = (actor == target) ? END_TSUMO : END_RON;
        st.focus = st.dealer;
        st.turn_kind = TURN_NONE;
        const int32_t fallback_won = (actor == target) ? st.last_draw
                                                       : (st.claim_tile >= 0 ? st.claim_tile : st.won_tile);
        st.won_tile = ev.has("pai") ? parse_mjai_tile(ev.at("pai").as_string("pai")) : fallback_won;
        st.claim_tile = -1;
        st.claim_from = -1;
        st.kyotaku = 0;
        apply_terminal_settlement(ev, st);
        if (actor == cfg_.seat) {
            st.seats[actor].shown = true;
        }
        if (ev.has("tehai") && ev.at("tehai").is_array()) {
            const auto& arr = ev.at("tehai").as_array("tehai");
            bool any_known = false;
            int32_t known_count = 0;
            std::array<int32_t, 37> h{};
            for (const auto& tv : arr) {
                const int32_t t37 = parse_mjai_tile(tv.as_string("tehai"));
                if (t37 >= 0) {
                    ++h[t37];
                    ++known_count;
                    any_known = true;
                }
            }
            if (any_known) {
                const int32_t expected_without_won = 13 - 3 * st.seats[actor].meld_count;
                if (actor == target && st.won_tile >= 0 && known_count == expected_without_won) {
                    ++h[st.won_tile];
                }
                if (actor != cfg_.seat) {
                    st.seats[actor].hand37 = h;
                }
                st.seats[actor].shown = true;
            }
        }
        if (ev.has("tehais") && ev.at("tehais").is_array()) {
            const auto& th = ev.at("tehais").as_array("tehais");
            if (static_cast<int32_t>(th.size()) >= P) {
                for (int32_t s = 0; s < P; ++s) {
                    if (!th[static_cast<size_t>(s)].is_array()) continue;
                    const auto& arr = th[static_cast<size_t>(s)].as_array("tehais[]");
                    bool any_known = false;
                    std::array<int32_t, 37> h{};
                    for (const auto& tv : arr) {
                        const int32_t t37 = parse_mjai_tile(tv.as_string("tehai"));
                        if (t37 >= 0) { ++h[t37]; any_known = true; }
                    }
                    if (any_known) {
                        st.seats[s].hand37 = h;
                        st.seats[s].shown = true;
                    }
                }
            }
        }
        emit_frame = true;
        return;
    }

    if (type == "ryukyoku") {
        st.phase = PHASE_HAND_END;
        st.ended = ev.has("reason") ? parse_ryukyoku_reason(ev.at("reason").as_string("reason")) : END_EXHAUSTIVE;
        st.focus = st.dealer;
        st.turn_kind = TURN_NONE;
        st.claim_tile = -1;
        st.claim_from = -1;
        apply_terminal_settlement(ev, st);
        if (ev.has("tehais") && ev.at("tehais").is_array()) {
            const auto& th = ev.at("tehais").as_array("tehais");
            if (static_cast<int32_t>(th.size()) >= P) {
                for (int32_t s = 0; s < P; ++s) {
                    if (!th[static_cast<size_t>(s)].is_array()) continue;
                    const auto& arr = th[static_cast<size_t>(s)].as_array("tehais[]");
                    bool any_known = false;
                    std::array<int32_t, 37> h{};
                    for (const auto& tv : arr) {
                        const int32_t t37 = parse_mjai_tile(tv.as_string("tehai"));
                        if (t37 >= 0) { ++h[t37]; any_known = true; }
                    }
                    if (any_known) {
                        st.seats[s].hand37 = h;
                        st.seats[s].shown = true;
                    }
                }
            }
        }
        emit_frame = true;
        return;
    }
}

std::string MjaiProjector::action_to_mjai_json(int32_t action_id, const RiichiTableState& st, bool for_live_reply) const {
    const bool is_3p = st.is_3p();
    const int32_t F = st.tile_families();
    const int32_t gbase = st.tile_keys() * F;
    const int32_t seat = cfg_.seat;
    const SeatState& vs = st.seats[seat];

    if (action_id == gbase + 0) return "{\"type\":\"none\"}";
    if (action_id == gbase + 1) return "{\"type\":\"ryukyoku\",\"actor\":" + std::to_string(seat) + ",\"reason\":\"kyuushu\"}";
    if (action_id >= gbase) return "";

    const int32_t row = action_id / F;
    const int32_t fam = action_id % F;
    const int32_t tt = row_to_tile_type(row, is_3p);
    const int32_t rid = tile_type_red_id(tt);

    if (fam >= 4 && fam <= 7) {
        if (for_live_reply) {
            return "{\"type\":\"reach\",\"actor\":" + std::to_string(seat) + "}";
        }
        const bool red = (fam == 5 || fam == 7);
        const bool tsumogiri = (fam == 6 || fam == 7);
        const int32_t t37 = (red && rid >= 0) ? rid : tt;
        return "{\"type\":\"reach_dahai\",\"actor\":" + std::to_string(seat) +
               ",\"pai\":" + json_escape(format_mjai_tile(t37)) +
               ",\"tsumogiri\":" + (tsumogiri ? "true" : "false") + "}";
    }
    if (fam <= 3) {
        const bool red = (fam == 1 || fam == 3);
        const bool tsumogiri = (fam == 2 || fam == 3);
        const int32_t t37 = (red && rid >= 0) ? rid : tt;
        return "{\"type\":\"dahai\",\"actor\":" + std::to_string(seat) +
               ",\"pai\":" + json_escape(format_mjai_tile(t37)) +
               ",\"tsumogiri\":" + (tsumogiri ? "true" : "false") + "}";
    }
    if (fam == 8) {
        // Check if added kan or closed kan.
        for (int32_t m = 0; m < vs.meld_count; ++m) {
            if (vs.melds[m].active && vs.melds[m].is_pon && vs.melds[m].target_type == tt) {
                const int32_t t37 = (rid >= 0 && vs.hand37[rid] > 0) ? rid : tt;
                const std::string c0 =
                    (vs.melds[m].contains_red && rid >= 0) ? format_mjai_tile(rid) : format_mjai_tile(tt);
                const std::string c_ord = format_mjai_tile(tt);
                return "{\"type\":\"kakan\",\"actor\":" + std::to_string(seat) +
                       ",\"pai\":" + json_escape(format_mjai_tile(t37)) +
                       ",\"consumed\":[" + json_escape(c0) + "," + json_escape(c_ord) + "," + json_escape(c_ord) + "]}";
            }
        }
        std::ostringstream oss;
        oss << "{\"type\":\"ankan\",\"actor\":" << seat << ",\"consumed\":[";
        int32_t emitted = 0;
        if (rid >= 0 && vs.hand37[rid] > 0) {
            oss << json_escape(format_mjai_tile(rid));
            ++emitted;
        }
        while (emitted < 4) {
            if (emitted) oss << ",";
            oss << json_escape(format_mjai_tile(tt));
            ++emitted;
        }
        oss << "]}";
        return oss.str();
    }
    if (fam == 9) {
        return "{\"type\":\"hora\",\"actor\":" + std::to_string(seat) +
               ",\"target\":" + std::to_string(seat) +
               ",\"pai\":" + json_escape(format_mjai_tile(st.last_draw)) + "}";
    }
    if (fam == 10) {
        return "{\"type\":\"hora\",\"actor\":" + std::to_string(seat) +
               ",\"target\":" + std::to_string(st.claim_from) +
               ",\"pai\":" + json_escape(format_mjai_tile(st.claim_tile)) + "}";
    }
    if (fam == 11 || fam == 12) {
        const std::string c0 = (fam == 12 && rid >= 0) ? format_mjai_tile(rid) : format_mjai_tile(tt);
        const std::string c1 = format_mjai_tile(tt);
        return "{\"type\":\"pon\",\"actor\":" + std::to_string(seat) +
               ",\"target\":" + std::to_string(st.claim_from) +
               ",\"pai\":" + json_escape(format_mjai_tile(st.claim_tile)) +
               ",\"consumed\":[" + json_escape(c0) + "," + json_escape(c1) + "]}";
    }
    if (fam == 13) {
        std::ostringstream oss;
        oss << "{\"type\":\"daiminkan\",\"actor\":" << seat
            << ",\"target\":" << st.claim_from
            << ",\"pai\":" << json_escape(format_mjai_tile(st.claim_tile)) << ",\"consumed\":[";
        int32_t emitted = 0;
        if (rid >= 0 && vs.hand37[rid] > 0) { oss << json_escape(format_mjai_tile(rid)); ++emitted; }
        while (emitted < 3) {
            if (emitted) oss << ",";
            oss << json_escape(format_mjai_tile(tt));
            ++emitted;
        }
        oss << "]}";
        return oss.str();
    }
    if (is_3p && fam == 14) {
        return "{\"type\":\"kita\",\"actor\":" + std::to_string(seat) + ",\"pai\":\"N\"}";
    }
    if (!is_3p && fam >= 14 && fam <= 19) {
        const bool use_red = (fam >= 17);
        const int32_t pos = (fam - 14) % 3;  // 0=low, 1=mid, 2=high
        const int32_t low_t = tt - pos;
        int32_t c_types[2];
        int32_t ci = 0;
        for (int32_t off = 0; off < 3; ++off) {
            if (low_t + off != tt) c_types[ci++] = low_t + off;
        }
        auto pick_tile = [&](int32_t ct) {
            const int32_t cr = tile_type_red_id(ct);
            if (use_red && cr >= 0 && vs.hand37[cr] > 0) return format_mjai_tile(cr);
            return format_mjai_tile(ct);
        };
        return "{\"type\":\"chi\",\"actor\":" + std::to_string(seat) +
               ",\"target\":" + std::to_string(st.claim_from) +
               ",\"pai\":" + json_escape(format_mjai_tile(st.claim_tile)) +
               ",\"consumed\":[" + json_escape(pick_tile(c_types[0])) + "," + json_escape(pick_tile(c_types[1])) + "]}";
    }
    return "{\"type\":\"none\"}";
}

std::string MjaiProjector::decision_json(const uint8_t* mask) const {
    std::string result = "{\"held\":[";
    bool first = true;
    for (int32_t tile = 0; tile < 37; ++tile) {
        if (state_.seats[cfg_.seat].hand37[tile] > 0) {
            if (!first) result += ',';
            result += std::to_string(tile);
            first = false;
        }
    }
    result += "],\"actions\":[";
    first = true;
    for (int32_t id = 0; id < state_.actions(); ++id) {
        if (!mask[id]) continue;
        const auto event = action_to_mjai_json(id, state_, false);
        if (event.empty()) continue;
        if (!first) result += ',';
        result += "[" + std::to_string(id) + "," + event + "]";
        first = false;
    }
    return result + "]}";
}

}  // namespace miai_projection::riichi
