"""Recreate only Mikiri's MIT observation projector from the pinned source commit."""
import argparse
import json
from pathlib import Path
import subprocess
from checkpoints import RELEASE
from release_io import staged_directory


def generate(repository, output):
    def read(path):
        return subprocess.check_output(
            ["git", "show", RELEASE["revision"] + ":" + path],
            cwd=repository).decode("utf-8")

    files = {p: read("src/mikiri/" + p) for p in (
        "core/json_lite.hpp", "riichi/dp_distance.hpp", "riichi/dp_distance.cpp",
        "riichi/table_state.hpp", "riichi/projection.cpp")}
    # Keep the upstream counter but silence Clang's unused warning under -Werror.
    key = "riichi/dp_distance.cpp"
    files[key] = files[key].replace("int kan_count = 0;", "[[maybe_unused]] int kan_count = 0;")
    # Keep the original projection and move labels. Omit the CPU runner, weights,
    # GEMM, session caches and all filesystem discovery of the bot catalog.
    for suffix, ranges in {
        "hpp": [(2,4), (7,17), (46,107)],
        "cpp": [(1,119), (126,166), (218,239), (249,298), (309,859), (899,1042)]
    }.items():
        path = "riichi/mjai_session." + suffix
        lines = read("src/mikiri/" + path).splitlines(keepends=True)
        files[path] = "".join("".join(lines[i-1:j]) for i, j in ranges)
        files[path] += "}  // namespace mikiri::riichi\n"
    bots = json.loads(read("mikiri.json"))
    code = ['#include "mikiri/riichi/mjai_session.hpp"', 'namespace mikiri::riichi {',
            'std::array<int32_t, 4> bot_weights(int32_t players, const std::string& id) {']
    for players, profiles in bots.items():
        for name, row in profiles.items():
            code.append(f'    if (players == {players} && id == "{name}") return {{' +
                        ", ".join(map(str, row)) + "};")
    code.extend(['    throw std::invalid_argument("Invalid Miai profile");', '}', '}'])
    files["riichi/bots.cpp"] = "\n".join(code)
    with staged_directory(output) as staging:
        write_sources(files, staging)


def write_sources(files, output):
    for path, data in files.items():
        # Do not collide with an application that independently links Mikiri.
        data = data.replace("mikiri::", "miai_projection::").replace("namespace mikiri", "namespace miai_projection")
        header = "// Derived from Mikiri v2613. Copyright (c) 2026 nanomena. MIT, see licenses/Mikiri-MIT.txt.\n"
        dest = output / "mikiri" / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(header + "\n".join(s.rstrip() for s in data.splitlines()).rstrip() + "\n")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("repository", type=Path)
    cli.add_argument("destination", type=Path)
    args = cli.parse_args()
    generate(args.repository, args.destination)
