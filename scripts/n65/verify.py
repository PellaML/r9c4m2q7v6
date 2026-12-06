import json
import struct
import sys
from pathlib import Path


BOUNDARIES = [0x0000, 0x1001, 0x1200, 0x1c04, 0x3001, 0x37ff, 0x3bff, 0x3c00]
EXTRAS = [(0x1200, 0x3bff), (0x3401, 0x3500), (0x37ff, 0x3500)]


def check(ok, message):
    if not ok:
        raise ValueError(message)


def half(word):
    return struct.unpack("<e", struct.pack("<H", word))[0]


def word(value):
    return struct.unpack("<H", struct.pack("<e", value))[0]


def hex16(value):
    return f"0x{value:04x}"


def reference_cases():
    sources = [word(half(word(i)) * half(0x1c04)) for i in range(256)] + BOUNDARIES
    rows = []
    for src, dst in [(s, d) for d in (0, 0x3c00) for s in sources] + EXTRAS:
        complement = 1 - half(src)
        rounded = word(half(dst) * half(word(complement)))
        wide = word(half(dst) * complement)
        rows.append([src, dst, rounded, wide])
    check([r[2] for r in rows[520:528]] ==
          [0x3c00, 0x3bff, 0x3bfe, 0x3bf8, 0x3b00, 0x3800, 0x1000, 0], "boundary oracle")
    check([r[2:] for r in rows[528:]] ==
          [[0x3bfd, 0x3bfe], [0x3380, 0x337f], [0x3100, 0x3101]], "extra oracle")
    return rows


def read_pixels(raw_hex, case):
    raw = bytes.fromhex(raw_hex)
    width, height = case["size"]
    pitch, offset = case["readback_pitch"], case["readback_offset"]
    suffix, marker = case["readback_suffix_bytes"], case["padding_byte"]
    check(len(raw) == offset + height * pitch + suffix and pitch > width * 2 and
          offset > 0 and suffix > 0, "padded buffer extent")
    padding = bytearray(raw[:offset])
    pixels = []
    for y in range(height):
        start = offset + y * pitch
        pixels.extend(struct.unpack_from(f"<{width}H", raw, start))
        padding.extend(raw[start + width * 2:start + pitch])
    padding.extend(raw[-suffix:])
    return pixels, padding == bytes([marker]) * len(padding)


def assess_a(case):
    refs = reference_cases()
    check(refs == case["cases"], "native source and reference table")
    check(case["size"] == [532, 5] and case["origin"] == [2, 1] and
          case["row_pair_counts"] == [264, 264, 3] and case["alpha_columns"] == [0, 1],
          "paired-column layout")
    check(case["format"] == "r16Float" and case["linear_buffer_backed"] and case["sample_count"] == 1
          and (case["load"], case["store"], case["write_mask"]) == ("load", "store", "all")
          and case["rgb"] == ["zero", "oneMinusSourceColor", "add"]
          and case["alpha"] == ["zero", "zero", "add"], "attachment setup")
    width, height = case["size"]
    initial = [0x3900 + ((x + 17 * y) & 127) for y in range(height) for x in range(width)]
    starts = []
    for row, count in enumerate(case["row_pair_counts"], start=1):
        for col in range(count):
            left = width * row + 2 + col * 2
            initial[left:left + 2] = [refs[len(starts)][1]] * 2
            starts.append(left)
    active = {i + alpha for i in starts for alpha in (0, 1)}
    outside = sorted(set(range(width * height)) - active)
    runs = {}
    for run in case["runs"]:
        mode, blend = run["compile"]["math_mode"], run["blend"]
        name = mode + ("_blend" if blend else "_replace")
        check(name not in runs, "duplicate run")
        padding_ok = preload_ok = True
        images = {}
        for draw in ("scissored", "unscissored"):
            before, before_pad = read_pixels(run[draw]["preload_le_hex"], case)
            images[draw], after_pad = read_pixels(run[draw]["output_le_hex"], case)
            padding_ok &= before_pad and after_pad
            preload_ok &= before == initial
        actual, full = images["scissored"], images["unscissored"]
        scissor_guards = all(actual[i] == initial[i] for i in outside)
        # The background source is exactly one half, so the full draw halves each guard destination.
        full_guards = all(full[i] == (initial[i] - 0x400 if blend else 0x3800) for i in outside)
        reference_equal = all(actual[i] == full[i] for i in active)
        required_matches = [0, 0]
        replace_matches = 0
        alpha_equal = 0
        first = None
        extras = []
        for idx, (left, (src, dst, rounded, wide)) in enumerate(zip(starts, refs)):
            pair = actual[left:left + 2]
            alpha_equal += pair[0] == pair[1]
            expected = rounded if blend else src
            for alpha, native in enumerate(pair):
                if idx < 528:
                    required_matches[idx // 264] += native == expected
                if not blend:
                    replace_matches += native == src
                if (idx < 528 or not blend) and native != expected and first is None:
                    first = {"case_index": idx, "xy": [(left + alpha) % width, left // width],
                             "math": mode, "blend": blend, "source": hex16(src), "destination": hex16(dst),
                             "alpha": alpha, "expected": hex16(expected), "observed": hex16(native)}
            if blend and idx >= 528:
                extras.append({"source": hex16(src), "destination": hex16(dst), "rounded": hex16(rounded),
                               "wide": hex16(wide), "observed_alpha_0_1": list(map(hex16, pair)),
                               "model_alpha_0_1": ["rounded" if v == rounded else "wide" if v == wide else "other"
                                                   for v in pair]})
        summary = {
            "preloads_exact": preload_ok, "padding_intact": padding_ok, "scissor_guards_intact": scissor_guards,
            "unscissored_guards_exact": full_guards, "active_equals_unscissored": reference_equal,
            "alpha_pairs_equal": alpha_equal, "alpha_pairs_tested": len(starts),
            "required_pixels_per_destination": 528, "zero_matches": required_matches[0],
            "one_matches": required_matches[1], "first_difference": first,
        }
        if blend:
            summary["boundary_one_alpha_0_1"] = [[hex16(v) for v in actual[starts[i]:starts[i] + 2]]
                                                 for i in range(520, 528)]
            summary["characterization"] = extras
        else:
            summary["replacement_matches"] = replace_matches
            summary["replacement_pixels"] = len(active)
        runs[name] = summary
    check(set(runs) == {"safe_blend", "safe_replace", "fast_blend", "fast_replace"}, "math and control coverage")
    return {"boundary_sources": list(map(hex16, BOUNDARIES)), "runs": runs}


def assess_b(case):
    check(case["format"] == "rgba32Uint" and case["size"] == [32, 32] and case["sample_count"] == 1
          and case["rect_xywh"] == [8, 8, 7, 9] and case["clip_w"] == 1 and case["ramp_length"] == 8192,
          "strip setup")
    x0, y0, w, h = case["rect_xywh"]
    expected_corners = [[2 * (x0 + x) / 32 - 1, 1 - 2 * (y0 + y) / 32, 4918, x + w * y - 3.5]
                        for x, y in [(0, 0), (w, 0), (0, h), (w, h)]]
    check(case["corners_tl_tr_bl_br"] == expected_corners, "vertex inputs")
    diagonals = {}
    border = [case["sentinel"]] * 4
    orders = {"tr_bl": [0, 1, 2, 3], "tl_br": [1, 0, 3, 2]}
    for strip in case["strips"]:
        name = strip["diagonal"]
        check(name not in diagonals and strip["order"] == orders[name], "strip order")
        pixels = strip["pixels_rgba32uint"]
        check(len(pixels) == 32 and all(len(r) == 32 for r in pixels), "raw integer extent")
        exact = below = other = covered = border_matches = indices = bytes_matching = 0
        exact_constant = below_constant = 0
        classes = [[] for _ in range(h)]
        first_other = None
        for y, row in enumerate(pixels):
            for x, pixel in enumerate(row):
                check(len(pixel) == 4, "integer record width")
                if not (x0 <= x < x0 + w and y0 <= y < y0 + h):
                    border_matches += pixel == border
                    continue
                index = x - x0 + w * (y - y0)
                exact_words = [0x4599b000, 4918, index, (4918 + index) % 256]
                below_words = [0x4599afff, 4917, index, (4917 + index) % 256]
                covered += pixel != border
                indices += pixel[2] == index
                bytes_matching += (pixel != border and pixel[1] + pixel[2] < case["ramp_length"]
                                   and pixel[3] == (pixel[1] + pixel[2]) % 256)
                exact_constant += pixel[:2] == exact_words[:2]
                below_constant += pixel[:2] == below_words[:2]
                if pixel == exact_words:
                    exact += 1
                    code = "E"
                elif pixel == below_words:
                    below += 1
                    code = "L"
                else:
                    other += 1
                    code = "?"
                    if first_other is None:
                        first_other = {"xy": [x, y], "observed": pixel, "exact": exact_words, "lower": below_words}
                classes[y - y0].append(code)
        diagonals[name] = {
            "exact_all_four": exact, "one_ulp_lower_all_four": below, "other_all_four": other,
            "constant_and_int_exact": exact_constant, "constant_and_int_one_ulp_lower": below_constant,
            "covered": covered, "expected_covered": w * h, "border_untouched": border_matches,
            "border_pixels": 32 * 32 - w * h, "floor_index_matches": indices, "ramp_byte_matches": bytes_matching,
            "classes_by_row": ["".join(row) for row in classes], "first_other": first_other,
        }
    check(set(diagonals) == set(orders), "two diagonals")
    return {"class_legend": {"E": "exact", "L": "one ULP lower", "?": "other"}, "diagonals": diagonals}


def assess(result):
    return {"case_a": assess_a(result["case_a"]), "case_b": assess_b(result["case_b"])}


if __name__ == "__main__":
    path = Path(sys.argv[1])
    result = json.loads(path.read_bytes())
    result["assessment"] = assess(result)
    path.write_text(json.dumps(result, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")
    print("Verified reference tables, decoded full readbacks and classified both strips.")
