"""Restore Android's eleven frozen point transforms from local inputs."""
import hashlib
import json
from pathlib import Path

import numpy as np

from profile_source import engine_v2 as v2
from profile_source.signature_g3 import prepare_g3, develop_g3

here = Path(__file__).resolve().parent
src = here / "profile_source"
out = here / "app/src/main/assets/looks"
expected = json.loads((src / "sha256.json").read_text(encoding="utf-8"))
tables = {p.name: p.read_bytes() for p in (src / "tables").glob("*.g?lut")}

axis = (257**np.linspace(0, 1, 33) - 1) / 64
grid = np.stack(np.meshgrid(axis, axis, axis, indexing="ij"), -1).reshape(-1, 3)
prepared = prepare_g3(grid)
params = json.loads((src / "signature_g3_1_candidates.json").read_text(encoding="utf-8"))
for name, recipe in params["candidates"].items():
    # Spatial falloff and detail belong to the renderer.
    tables[name + ".g31"] = develop_g3(prepared, recipe).astype("<f4").tobytes()
neutral = v2.load_v2_experimental_profiles()["PureRAW Neutral"]
tables["Neutral.g31"] = v2.display_linear_v2(grid @ v2.REC_TO_SRGB_64.T, neutral).astype("<f4").tobytes()

# Complete verification before writing anything to the application.
if tables.keys() != expected.keys() or len(tables) != 11:
    raise ValueError("Unexpected set of Android profile tables")
for name, data in tables.items():
    values = np.frombuffer(data, "<f4").reshape(33, 33, 33, 3)
    if not np.isfinite(values).all() or hashlib.sha256(data).hexdigest() != expected[name]:
        raise ValueError(f"{name} differs from the frozen Android profile")
    print(name, values.min(), values.max())

out.mkdir(exist_ok=True, parents=True)
for name, data in tables.items():
    dest = out / name
    if not dest.exists() or dest.read_bytes() != data:
        dest.write_bytes(data)
