import hashlib
import json
from pathlib import Path
import sys

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from inspect_phase2a import inspect, verify
from test_decoder_v2_qualification import _write_synthetic_wedge_dng


def packet(folder):
    _write_synthetic_wedge_dng(folder / "original.dng", baseline_exposure=0.5)
    (folder / "rendered.jpg").write_bytes(b"opaque JPEG payload")
    capture = {"captureID": "a", "requestID": 3, "lens": {"id": "wide"},
               "byteCount": (folder / "original.dng").stat().st_size}
    (folder / "capture.json").write_text(json.dumps(capture))
    grid = {"rows": 10, "columns": 12}
    stages = {}
    for stage, name in (("decoder", "decoded"), ("preJPEG", "preJPEG"), ("jpeg", "jpeg")):
        np.full((10, 12, 3), 0.5, dtype="<f4").tofile(folder / (name + ".rgbf32"))
        stages[stage] = {"grid": grid, "domain": "linear-Rec2020" if name == "decoded" else "encoded-sRGB"}
    manifest = {"schema": "PureRAW.Phase2A.1", "outcome": "rendered", "captureID": "a",
                "request": capture, "stages": stages, "previewRejection": "stale",
                "fileSHA256": {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in folder.iterdir()}}
    (folder / "observation.json").write_text(json.dumps(manifest))
    return manifest


def test_sensor_planes_and_transfer(tmp_path):
    packet(tmp_path)
    report = inspect(tmp_path)
    assert report["preview"] == "stale"
    assert report["missingStages"] == ["afterExposureDerived", "jpegLinear", "preJPEGLinear"]
    for channel, plane in report["sensorPlanes"].items():
        assert plane["black"] == 528 and plane["white"] == 4095
        assert plane["full"]["atOrAboveWhite"] == (0.25 if channel.startswith("G") else 0.125)
    assert report["decodedCenterLinearY"]["p01_p10_p50_p90_p99_p999"][2] == pytest.approx(0.5)
    assert report["jpegCenterLinearY"]["p01_p10_p50_p90_p99_p999"][2] == pytest.approx(0.21404114)


def test_replay_hashes_and_cost_derived_from_passes(tmp_path):
    manifest = packet(tmp_path)
    hashes = manifest["fileSHA256"]
    passes = [{"tapped": tapped, "wallMS": ms, "jpegSHA256": hashes["rendered.jpg"]}
              for tapped, ms in zip([False, True, True, False], [100, 110, 112, 102])]
    replay = dict(capture="a", dngSHA256=hashes["original.dng"], savedJPEGHash=hashes["rendered.jpg"], passes=passes)
    file = tmp_path / "replay-test.json"
    file.write_text(json.dumps(replay))
    report = inspect(tmp_path)
    assert report["replays"][0]["identical"]
    assert report["replays"][0]["deltaMS"] == 10
    assert report["jpegVsPreJPEG"]["medianEV"] == 0
    passes[1]["jpegSHA256"] = "different"
    file.write_text(json.dumps(replay))
    assert not inspect(tmp_path)["replays"][0]["identical"]


def test_reject_incorrect_request_or_modified_payload(tmp_path):
    manifest = packet(tmp_path)
    manifest["request"]["requestID"] = 4
    (tmp_path / "observation.json").write_text(json.dumps(manifest))
    with pytest.raises(ValueError, match="identity"):
        verify(tmp_path)
    (tmp_path / "original.dng").write_bytes(b"changed")
    with pytest.raises(ValueError, match="checksum"):
        verify(tmp_path)
