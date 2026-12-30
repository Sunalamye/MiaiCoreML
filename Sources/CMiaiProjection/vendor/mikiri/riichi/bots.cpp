// Derived from Mikiri v2613. Copyright (c) 2026 nanomena. MIT, see licenses/Mikiri-MIT.txt.
#include "mikiri/riichi/mjai_session.hpp"
namespace miai_projection::riichi {
std::array<int32_t, 4> bot_weights(int32_t players, const std::string& id) {
    if (players == 3 && id == "A") return {12, 6, 1};
    if (players == 3 && id == "B") return {8, 8, 1};
    if (players == 3 && id == "C") return {6, 12, 1};
    if (players == 4 && id == "A") return {9, 3, 3, 1};
    if (players == 4 && id == "B") return {6, 6, 6, 1};
    if (players == 4 && id == "C") return {3, 3, 9, 1};
    if (players == 4 && id == "H") return {3, 3, 9, 1};
    throw std::invalid_argument("Invalid Miai profile");
}
}
