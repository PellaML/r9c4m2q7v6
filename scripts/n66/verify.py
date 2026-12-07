import base64
import hashlib
import json
import struct
import sys
from collections import Counter
from pathlib import Path


INPUT = (0x4599b000, 0x80000000, 0x00000001, 0x7cf01234)
SENTINEL = (0xffff,) * 4
WEIGHTS = {
    "center_perspective": [(0.375,) * 4, (1.75,) * 4, (3.0,) * 4],
    "center_no_perspective": [(1.0, 1.5, 2.25, 0.75)],
}
ORDERS = {"tr_bl": (0, 1, 2, 3), "tl_br": (1, 0, 3, 2)}
FUNCTIONS = {"safe": "precise", "fast": "fast"}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def expected_vertices(weights, diagonal):
    corners = [(8, 8), (15, 8), (8, 17), (15, 17)]
    vertices = []
    for i in ORDERS[diagonal]:
        x, y = corners[i]
        w = weights[i]
        clip = ((x / 16 - 1) * w, (1 - y / 16) * w, 0.5 * w, w)
        vertices.append(struct.pack("<4f4I", *clip, *INPUT))
    return b"".join(vertices)


def measure(encoded):
    raw = base64.b64decode(encoded, validate=True)
    check(len(raw) == 32 * 32 * 16, "incorrect image extent")
    histograms = [Counter() for _ in INPUT]
    covered = border = exact = 0
    for i, pixel in enumerate(struct.iter_unpack("<4I", raw)):
        y, x = divmod(i, 32)
        if 8 <= x < 15 and 8 <= y < 17:
            check(pixel != SENTINEL, f"missing covered pixel at ({x}, {y})")
            covered += 1
            exact += pixel == INPUT
            for histogram, word in zip(histograms, pixel):
                histogram[word] += 1
        else:
            check(pixel == SENTINEL, f"changed border pixel at ({x}, {y}): {pixel}")
            border += 1
    return {
        "covered": covered,
        "border_sentinels": border,
        "input_rgba_exact_pixels": exact,
        "covered_word_counts": {
            c: {f"0x{word:08x}": n for word, n in sorted(counts.items())}
            for c, counts in zip("RGBA", histograms)
        },
        "image_sha256": hashlib.sha256(raw).hexdigest(),
    }


def assess(result):
    check(result["format"] == "rgba32Uint" and result["sample_count"] == 1
          and result["language_version"] == "3.1" and result["size"] == [32, 32]
          and result["rect_xywh"] == [8, 8, 7, 9] and tuple(result["sentinel_rgba"]) == SENTINEL
          and result["vertex_layout"] == ["clip_xyzw_f32", "varying_rgba_u32_bits"], "invalid setup")
    remaining = {(mode, qualifier, ws, diag) for mode in FUNCTIONS
                 for qualifier, cases in WEIGHTS.items() for ws in cases for diag in ORDERS}
    for draw in result["draws"]:
        mode, qualifier = draw["math_mode"], draw["interpolation"]
        ws, diag = tuple(draw["w_tl_tr_bl_br"]), draw["diagonal"]
        key = (mode, qualifier, ws, diag)
        check(key in remaining, f"unexpected or duplicate draw: {key}")
        remaining.remove(key)
        check(draw["math_functions"] == FUNCTIONS[mode], f"incorrect math functions: {key}")
        vertices = base64.b64decode(draw["vertices_le_base64"], validate=True)
        check(vertices == expected_vertices(ws, diag), f"incorrect vertex bytes: {key}")
        draw["measurement"] = measure(draw["pixels_rgba32uint_le_base64"])
    check(not remaining, f"missing draws: {remaining}")


if __name__ == "__main__":
    path = Path(sys.argv[1])
    result = json.loads(path.read_bytes())
    assess(result)
    path.write_bytes((json.dumps(result, sort_keys=True, separators=(",", ":")) + "\n").encode())
    print(f"Verified {len(result['draws'])} draws.")
