"""Independent oracle for the derived C++ projector. Files stay inside a private worker."""
import base64
import ctypes as ct
import json
import os
from pathlib import Path
import sys


def cases():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from reference import FIXTURES, chronological
    for players in (3, 4):
        fixture = Path(os.environ['MIAI_FIXTURES'])/FIXTURES[players]
        game = [json.loads(line) for line in fixture.read_bytes().splitlines()]
        events = []
        for _, ev in chronological(game):
            if ev['type'] == 'nukidora':
                ev.update(type='kita', pai='N')
            events.append(ev)
        for profile in ('A', 'B', 'C') + (('H',) if players == 4 else ()):
            yield players, game[0]['id'], profile, profile == 'B', events if profile in 'AH' else events[:12]

    def hand(tiles, after, players=4, dealer=0):
        assert len(tiles.split()) == 13, tiles
        start = dict(type='start_kyoku', bakaze='E', kyoku=dealer + 1, oya=dealer, honba=2,
                     kyotaku=1, dora_marker='3s', scores=[35000 if players == 3 else 25000]*players,
                     tehais=[tiles.split()] + [['?']*13 for _ in range(players - 1)])
        return players, 0, "A", False, [dict(type="start_game"), start] + after

    def draw(tile, actor=0): return dict(type="tsumo", actor=actor, pai=tile)
    def cut(tile, actor=0): return dict(type="dahai", actor=actor, pai=tile, tsumogiri=True)
    def call(kind, actor, tile, consumed, target=3):
        return dict(type=kind, actor=actor, target=target, pai=tile, consumed=consumed.split())

    wait = "1m 2m 3m 1p 2p 3p 1s 2s 3s E E E S"
    orphan = "1m 9m 1p 9p 1s 9s E S W N P F C"
    win = dict(type='hora', actor=0, target=0, pai='S', deltas=[12000,-4000,-4000,-4000])
    for tile in ('S', '5pr', '7m', '5p'):
        yield hand(wait, [draw(tile), win] if tile == 'S' else [draw(tile)])
    pairs = "1m 1m 4m 4m 7p 7p 9p 9p 2s 2s E E C"
    yield hand(pairs, [draw("C")])
    yield hand(pairs, [draw("?",3),cut("C",3)], dealer=3)
    yield hand(orphan, [draw("2p"), dict(type="ryukyoku")])
    yield hand(wait, [draw("?", 3),cut('S',3),dict(type="hora",actor=0,target=3),
                      dict(type="hora", actor=2, target=3)], dealer=3)
    for held in ("5pr", "5p"):
        yield hand(wait.rsplit(" ", 1)[0] + " " + held, [draw("2s")])
    riichi = [draw("7s"),dict(type="reach",actor=0),cut("7s"),
              dict(type="reach_accepted",actor=0),draw("?",1),cut("8p",1),draw("E")]
    yield hand(wait, riichi)
    yield hand(wait, [draw("E"), dict(type="ankan",actor=0,consumed=["E"]*4),
                      dict(type="dora",dora_marker="4p"),draw("9p")])
    red = "1m 2m 3m 4p 5pr 5p 5p 6p 6s 7s 8s P P"
    plain = "1m 2m 3m 4p 5p 5p 5p 6p 6s 7s 8s P P"
    for called in ("3p","4p","5p","6p","7p"):
        for tiles in (red, plain):
            yield hand(tiles, [draw("?",3),cut(called,3)], dealer=3)
    for kind, tile, consumed in (("pon","5p","5p 5pr"),("chi","4p","5pr 6p"),("daiminkan","5p","5pr 5p 5p")):
        seq = [draw("?",3),cut(tile,3),call(kind,0,tile,consumed)]
        if kind == 'pon':
            seq.extend([cut("6s"),draw("?",1),cut("2s",1),draw("1p"),
                        call("kakan", 0, "5p", "5pr 5p 5p"),draw("8p")])
        if kind == "daiminkan":
            seq.append(draw("9p"))
        yield hand(red, seq, dealer=3)
    north = "1m 9m 1p 2p 3p 1s 2s 3s E E E S N"
    yield hand(north, [draw("9s"),dict(type='kita',actor=0,pai="N"),draw("2p")], players=3)
    # In 3p, the projector treats a missing manzu row as a no-op, including
    # a syntactically valid but out-of-set opponent tile.
    yield hand(north, [draw("?",2),cut("4m",2)], players=3, dealer=2)


def render(folder):
    sys.path.insert(0, str(Path(os.environ['MIAI_NATIVE'])/'bindings/python'))
    from mikiri import MikiriLibrary
    library = MikiriLibrary(Path(os.environ["MIAI_NATIVE_LIB"]))
    with (folder/"expected.jsonl").open("x") as output:
        for index, (players, seat, profile, east, events) in enumerate(cases()):
            projector = library.new_projector(players=players, seat=seat, bot=profile, east_only=east)
            try:
                print(json.dumps([index, players, seat, profile, east]), file=output)
                for event in events:
                    expected = projector.apply(event)
                    data = None
                    if expected is not None:
                        data = [base64.b64encode(arr.tobytes()).decode() for arr in (expected.cells, expected.mask)]
                        data.append(dict(held=expected.held, actions=expected.actions))
                    print(json.dumps([event, data], separators=(',', ':')), file=output)
            finally:
                projector.close()


def compare(folder):
    lib = ct.CDLL(str(folder/"project.dylib"))
    create, destroy, step = lib.miai_create, lib.miai_destroy, lib.miai_project
    create.argtypes, create.restype = [ct.c_int32]*3 + [ct.c_char_p], ct.c_void_p
    destroy.argtypes, destroy.restype = [ct.c_void_p], None
    step.argtypes = [ct.c_void_p, ct.c_char_p, ct.c_void_p, ct.c_size_t, ct.c_void_p, ct.c_size_t,
                     ct.POINTER(ct.c_char_p)]
    step.restype = ct.c_int
    print('CHECK_STARTED', flush=True)
    assert not create(4, 0, 0, None), "missing profile"
    assert not create(3, 3, 0, b'A'), "out-of-range viewer"
    assert not create(4, 0, 0, b'X'), "unknown profile"
    count = hands = 0
    handle = None
    try:
        with (folder/"expected.jsonl").open() as source:
            for raw in source:
                entry = json.loads(raw)
                if len(entry) == 5:
                    if handle: destroy(handle)
                    index, players, seat, profile, east = entry
                    handle = create(players, seat, int(east), profile.encode())
                    assert handle, f"profile {players}p {profile} was rejected"
                    size, actions = (31 * 60, 409) if players == 3 else (39 * 72, 684)
                    cells, mask = (ct.c_int16*size)(), (ct.c_uint8*actions)()
                    out = ct.c_char_p()
                    # Actual allocations always have full capacity.
                    for a,b in ((size - 1, actions), (size, actions - 1)):
                        code = step(handle, b'{"type":"start_game"}', cells, a, mask, b, ct.byref(out))
                        assert code == -1, f"invalid dimensions {a}/{b}"
                    hands += 1
                    line = 0
                    continue
                line += 1
                event, expected = entry
                code = step(handle, json.dumps(event).encode(), cells, size, mask, actions, ct.byref(out))
                loc = f"case {index} event {line} {event['type']}"
                assert code == int(expected is not None), f"{loc} emitted {code}"
                if not code:
                    assert not out.value, f"{loc} stale decisions"
                    continue
                count += 1
                for field, result, ref in zip(("cell", "legal"), (cells, mask), expected[:2]):
                    truth = base64.b64decode(ref)
                    if bytes(result) != truth:
                        at = next(i for i,(x,y) in enumerate(zip(bytes(result), truth)) if x != y)
                        raise AssertionError(f"{loc} wrong {field} at byte {at}")
                assert out.value and json.loads(out.value) == expected[2], f"{loc} held tiles or action labels"
    finally:
        if handle: destroy(handle)
    assert count >= 1300 and hands >= 20, "incomplete projector fixture"
    print(f"CHECK_PASSED {hands} traces {count} frames")


if __name__ == "__main__":
    compare(Path.cwd())
