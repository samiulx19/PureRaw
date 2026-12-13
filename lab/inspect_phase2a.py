"""Read a local unzipped Phase 2A packet. Print only measurements, never images or paths."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import numpy as np
import rawpy
import tifffile


def verify(folder):
    manifest = json.loads((folder / "observation.json").read_bytes())
    if manifest["schema"] != "PureRAW.Phase2A.1":
        raise ValueError("Unknown schema")
    hashes = manifest["fileSHA256"]
    required = {"capture.json", "original.dng"}
    if manifest["outcome"] == "rendered":
        required.add("rendered.jpg")
    if "previewStamp" in manifest:
        required.update(("preview.ycbcr", "preview.pgm"))
    if not required.issubset(hashes):
        raise ValueError("Missing required evidence")
    for name, expected in hashes.items():
        if not name or Path(name).name != name or (folder / name).resolve().parent != folder.resolve():
            raise ValueError("Invalid packet entry")
        if hashlib.sha256((folder / name).read_bytes()).hexdigest() != expected:
            raise ValueError("Payload checksum mismatch")
    capture = json.loads((folder / "capture.json").read_bytes())
    request = manifest["request"]
    if (capture["captureID"] != manifest["captureID"] or capture["requestID"] != request["requestID"]
            or capture["lens"] != request["lens"] or capture["byteCount"] != (folder / "original.dng").stat().st_size):
        raise ValueError("Request or original identity mismatch")
    return manifest, capture


def distribution(values):
    v = np.asarray(values, dtype=np.float32)
    v = v[np.isfinite(v)]
    if v.size == 0:
        raise ValueError("No finite samples")
    return dict(count=int(v.size), p01_p10_p50_p90_p99_p999=np.percentile(v, [1, 10, 50, 90, 99, 99.9]).tolist(),
                belowBlack=float((v < 0).mean()), atOrBelowBlack=float((v <= 0).mean()),
                atOrAboveWhite=float((v >= 1).mean()), aboveWhite=float((v > 1).mean()))


def mosaic(path):
    # Original sensor coordinates. Avoid demosaic, rotation, WB and render gains.
    with rawpy.imread(str(path)) as raw:
        pattern = raw.raw_pattern
        if pattern is None or pattern.shape != (2, 2):
            raise ValueError("Expected a Bayer mosaic")
        pixels = raw.raw_image_visible
        colors = raw.raw_colors_visible
        planes = {}
        for row in range(2):
            for col in range(2):
                index = int(colors[row, col])
                label = chr(raw.color_desc[index])
                if label == "G":
                    label = "G2" if "G1" in planes else "G1"
                black = int(raw.black_level_per_channel[index])
                white = int((raw.camera_white_level_per_channel or [raw.white_level]*4)[index] or raw.white_level)
                if white <= black:
                    raise ValueError("Invalid white level")
                plane = (pixels[row::2, col::2].astype(np.float32) - black) / (white - black)
                h, w = plane.shape
                planes[label] = dict(black=black, white=white, originYX=[row, col], full=distribution(plane),
                                     center=distribution(plane[h*2//5:h*3//5, w*2//5:w*3//5]))
        if set(planes) != {"R", "G1", "G2", "B"}:
            raise ValueError("Unexpected CFA")
    with tifffile.TiffFile(path) as tiff:
        page = tiff.pages[0]
        tags = {tag.name: tag.value for tag in page.tags.values()
                if tag.name in {"BlackLevel", "WhiteLevel", "BaselineExposure", "Orientation",
                                "AsShotNeutral", "NoiseProfile", "ColorMatrix1", "ColorMatrix2",
                                "CalibrationIlluminant1", "CalibrationIlluminant2"}}
        exif = page.tags.get("ExifTag")
        if exif is not None and isinstance(exif.value, dict):
            for key in ("ExposureTime", "ISOSpeedRatings", "ExposureBiasValue", "FNumber"):
                if key in exif.value:
                    tags[key] = exif.value[key]
    return {"sensorPlanes": planes, "dngTagsRawRationals": tags}


def inspect(folder):
    manifest, capture = verify(folder)
    result = mosaic(folder / "original.dng")
    result["delivered"] = {key: capture.get(key) for key in ("isoSpeedRatings", "exposureSeconds", "orientation")}
    result["route"] = capture.get("renderDiagnostics", {}).get("renderingEngine")
    result["preview"] = manifest.get("previewRejection", "accepted" if "previewStamp" in manifest else "unavailable")
    req = manifest["request"]
    hw = req.get("hardware", {})
    delivered_iso = (capture.get("isoSpeedRatings") or [None])[0]
    delivered_time = capture.get("exposureSeconds")
    for field, delivered in (("iso", delivered_iso), ("seconds", delivered_time)):
        for label, readings in (("hardware", hw), ("manual", req.get("requestedManual", {}))):
            reference = readings.get(field)
            if all(isinstance(v, (float, int)) and v > 0 and math.isfinite(v) for v in (reference, delivered)):
                result[f"{field}_delivered_over_{label}_EV"] = math.log2(delivered / reference)
    if all(isinstance(v, (float, int)) for v in (hw.get("bias"), req.get("userEV"), req.get("assistanceEV"))):
        result["hardwareMinusUserAndAssistEVBeforeLimits"] = hw["bias"] - req["userEV"] - req["assistanceEV"]
    result["replays"] = []
    for file in sorted(folder.glob("replay-*.json")):
        replay = json.loads(file.read_bytes())
        if replay["capture"] != manifest["captureID"] or replay["dngSHA256"] != manifest["fileSHA256"]["original.dng"]:
            raise ValueError("Replay identity mismatch")
        passes = replay["passes"]
        if [p["tapped"] for p in passes] != [False, True, True, False]:
            raise ValueError("Unexpected replay order")
        saved = manifest["fileSHA256"]["rendered.jpg"]
        match = replay["savedJPEGHash"] == saved and all(p["jpegSHA256"] == saved for p in passes)
        base = (passes[0]["wallMS"] + passes[3]["wallMS"]) / 2
        delta = (passes[1]["wallMS"] + passes[2]["wallMS"]) / 2 - base
        result["replays"].append({"identical": match, "deltaMS": delta, "deltaPercent": 100 * delta / max(.001, base)})
    linear = {}
    if manifest["outcome"] == "rendered":
        expected = {"decoder", "afterExposureDerived", "preJPEG", "preJPEGLinear", "jpeg", "jpegLinear"}
        result["missingStages"] = sorted(expected.difference(manifest["stages"]))
        for stage, name in (("decoder", "decoded"), ("preJPEG", "preJPEG"), ("jpeg", "jpeg")):
            if stage not in manifest["stages"]:
                continue
            grid = manifest["stages"][stage]["grid"]
            filename = name + ".rgbf32"
            if filename not in manifest["fileSHA256"]:
                raise ValueError("Unverified sample array")
            rgb = np.fromfile(folder / filename, dtype="<f4").reshape(grid["rows"], grid["columns"], 3)
            if name != "decoded":
                rgb = np.where(rgb <= .04045, rgb/12.92, ((rgb+.055)/1.055)**2.4)
            weights = [.2627, .6780, .0593] if manifest["stages"][stage]["domain"] == "linear-Rec2020" else [.2126, .7152, .0722]
            y = rgb @ weights
            linear[name] = y
            h, w = y.shape
            result[name + "CenterLinearY"] = distribution(y[h*2//5:h*3//5, w*2//5:w*3//5])
        if "preJPEG" in linear and "jpeg" in linear:
            before, after = linear["preJPEG"], linear["jpeg"]
            mask = (before > .02) & (before < .7) & (after > 0) & np.isfinite(after)
            if mask.any():
                ev = np.log2(after[mask] / before[mask])
                result["jpegVsPreJPEG"] = dict(samples=int(mask.sum()), medianEV=float(np.median(ev)),
                                              p90AbsoluteEV=float(np.percentile(abs(ev), 90)))
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    print(json.dumps(inspect(args.folder), indent=2, default=str, allow_nan=False))
