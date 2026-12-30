#!/usr/bin/env python3
"""Mutate every tile/seat/register feature write and mask site plus state transitions.
Compare the public C bridge with unmodified Mikiri v2613 on identical events.
"""
from pathlib import Path
import json
import os
import re
import shutil
import subprocess
import sys
from engine import ROOT, Mutation, arguments, classify_python, edit, execute, process
from projection_cases import render

BASE = "Sources/CMiaiProjection/"
RIICHI = BASE+"vendor/mikiri/riichi/"
BRIDGE = BASE+"Bridge.cpp"
PROJ = RIICHI+"projection.cpp"
BOTS = RIICHI+"bots.cpp"
SESSION = RIICHI+"mjai_session.cpp"
DISTANCE = RIICHI+"dp_distance.cpp"
SOURCES = (PROJ, BOTS, SESSION, DISTANCE, BRIDGE)
CHECK = "MikiriProjector.cells + mask + held + decoded MJAI actions"
COMPILER = ["xcrun", "clang++", "-std=c++17", "-O0", "-fPIC", "-I"+BASE+"include", "-I"+BASE+"vendor"]


def plan():
    for file in (PROJ, BOTS):
        registers = False
        for number, line in enumerate((ROOT/file).read_text().splitlines(), 1):
            area = None
            if file == BOTS and 'return {' in line:
                area = "profile"
                m = re.search(r'return \{(\d+),', line)
                expr = m.group(1)
                column, replacement = m.start(1)+1, str(int(expr)-1)
            elif "write_slot(" in line and "col++" in line:
                area = "feature"
                m = re.search(r"col\+\+, (.+), \w+_off\.data\(\)", line)
                expr = m.group(1)
                column, replacement = m.start(1)+1, "("+expr+") + 1"
            elif "reg_vals[15] =" in line:
                registers = True
            elif registers and "};" in line:
                registers = False
            elif registers:
                area = "register"
                expr = line.strip().removesuffix(",")
                column, replacement = line.index(expr)+1, "("+expr+") + 1"
            elif "out_mask[" in line and "= 1;" in line:
                area, expr, replacement = "legal", "1", "0"
                column = line.index("= 1;") + 3
            if area:
                yield Mutation(f"{area}-{number:04d}", area, file, number, column, expr, replacement, CHECK)

    for key, before, after in (
        ("seat-yaku", "encode_cat(seat_raw[f])", "encode_cat(seat_raw[f]) + 1"),
        ("tile-structure", "encode_cat(tile_raw[f])", "encode_cat(tile_raw[f]) + 1"),
        ("current-wait", "out.waits_current = compute_wait_mask_capped(hand34, owned.data(), is_3p);",
         "out.waits_current = 0;"),
        ("cut-wait", "out.waits_after_discard[t] = compute_wait_mask_capped(cand, owned.data(), is_3p);",
         "out.waits_after_discard[t] = 0;"),
        ("wait-filter", "return filtered;", "return 0;"),
        ("pairs", "        pairs += (hand34[t] == 2);", "        pairs += (hand34[t] == 3);")
    ):
        yield edit(DISTANCE, "distance", "distance-"+key, before, after, CHECK)

    for key, before, after in (
        ("no-bot", "if (!bot) return nullptr;", 'if (!bot) bot = "A";'),
        ("seat", "{seat, east != 0, bot}", "{0, east != 0, bot}"),
        ("east", "east != 0", "east == 0"),
        ("shape", "size != static_cast", "size == static_cast"),
        ("count", "count != static_cast", "count == static_cast"),
        ("lifetime", "*choices = nullptr;", "/* stale */"),
        ("emit", "if (!emit) return 0;", "if (emit) return 0;"),
        ("return", "return 1;", "return 0;")
    ):
        yield edit(BRIDGE, "bridge", "bridge-"+key, before, after, CHECK)

    for key, before, after in (
        ("initial-wall", "st.live_wall = (P == 3) ? 55 : 70;", "st.live_wall = (P == 3) ? 54 : 69;"),
        ("wall", "if (st.live_wall > 0) --st.live_wall;", "if (st.live_wall > 0) st.live_wall -= 0;"),
        ("last-tile", "st.is_haitei = !was_rinshan && (st.live_wall == 0);", "st.is_haitei = true;"),
        ("riichi", "st.seats[actor].riichi = true;", "st.seats[actor].riichi = false;"),
        ("declaration", "st.seats[actor].riichi_declared = true;", "st.seats[actor].riichi_declared = false;"),
        ("deposit", "++st.kyotaku;", "st.kyotaku += 0;"),
        ("score", "st.seats[actor].score -= 10;", "st.seats[actor].score -= 1;"),
        ("ippatsu", "st.seats[actor].ippatsu = true;", "st.seats[actor].ippatsu = false;"),
        ("draw", "++st.seats[actor].hand37[t37];", "st.seats[actor].hand37[t37] += 0;"),
        ("after-call", "st.turn_kind = TURN_CALL;", "st.turn_kind = TURN_NONE;"),
        ("tsumogiri", "RiverEntry{t37, tsumogiri,", "RiverEntry{t37, !tsumogiri,"),
        ("called", "st.seats[s].since_discard[tt] = true;", "st.seats[s].since_discard[tt] = false;"),
        ("declaration-follow", "st.seats[s].after_riichi[tt] = true;", "st.seats[s].after_riichi[tt] = false;"),
        ("north", "++seat.kita_count;", "seat.kita_count += 0;"),
        ("turn-kind", "was_rinshan ? TURN_RINSHAN : TURN_DRAW", "was_rinshan ? TURN_DRAW : TURN_RINSHAN"),
        ("kan", "st.phase = PHASE_CLAIM_AFTER_KAN;", "st.phase = PHASE_CLAIM_AFTER_KITA;"),
        ("kita", "st.phase = PHASE_CLAIM_AFTER_KITA;", "st.phase = PHASE_CLAIM_AFTER_KAN;"),
        ("dora", "st.dora_count < 5", "st.dora_count < 1"),
        ("winner", "st.seats[actor].shown = true;", "st.seats[actor].shown = false;"),
        ("settlement", "st.seats[s].score += dl", "st.seats[s].score -= dl"),
        ("win", "(actor == target) ? END_TSUMO : END_RON", "(actor != target) ? END_TSUMO : END_RON"),
        ("hold-red", "const bool red = (fam == 1 || fam == 3);", "const bool red = false;"),
        ("reach-discard", "const bool tsumogiri = (fam == 6 || fam == 7);", "const bool tsumogiri = false;"),
        ("furiten", "seat.furiten_by_discard = ((waits_current & seen) != 0);",
         "seat.furiten_by_discard = (waits_current & seen) == 0;")
    ):
        yield edit(SESSION, "table", "table-"+key, before, after, CHECK, 0)


def prepare(folder):
    shutil.copytree(ROOT/BASE, folder/BASE)
    render(folder)
    objects = {}
    for src in SOURCES:
        obj = Path(src).stem+".o"
        subprocess.run(COMPILER+["-c", src, "-o", obj], check=True, cwd=folder)
        objects[src] = obj
    return objects


def check(folder, objects, log, mutation):
    paths = dict(objects)
    if mutation:
        paths[mutation.file] = "altered.o"
        run, _ = process(COMPILER+["-c", mutation.file, "-o", "altered.o"], folder, log.with_suffix(".build.log"))
        if run["code"]:
            return dict(status="build-failed" if run["code"] != 124 else "timeout", **run)
    run, _ = process(COMPILER+["-dynamiclib", *paths.values(), "-o", "project.dylib"],
                     folder, log.with_suffix(".link.log"))
    if run["code"]:
        return dict(status="build-failed" if run["code"] != 124 else "timeout", **run)
    run, text = process([sys.executable, Path(__file__).with_name("projection_cases.py")], folder, log)
    run["status"] = classify_python(run, text)
    run["cases"] = CHECK
    return run


def baseline(folder, objects, output, probes):
    result = check(folder, objects, output.with_suffix(".log"), None)
    output.with_suffix(".json").write_text(json.dumps(result))
    if result["status"] != "survived":
        raise RuntimeError(f"Projector baseline failed: {result}")


if __name__ == "__main__":
    args = arguments(__doc__).parse_args()
    execute(args, list(plan()), prepare, check, baseline)
