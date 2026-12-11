# PureRAW V0.7.2 Handoff — Decoder Qualification (`PureRAW-decoder-v2-r2`) & Exposure Foundation

## Current Status
- **Branch:** `milestone/v0.7.2` (branched from `milestone/v0.7.1` @ `cedae18`; V0.7.1 tagged `v0.7.1` and pushed to `origin`)
- **Astra Reference Integrity:** All 7 original artifacts in `research/engine-v2/` and Astra's `PureRAW Neutral`, `PureRAW Signature`, and `PureRAW Monochrome` parameters remain **100% unmodified** (`python -B research/engine-v2/reference_engine.py` passes verbatim).
- **iOS Preservation:** Production iOS app (`V0.5`, `org.pureraw.camera`) remains untouched.
- **Private Data Exclusion:** All private DNGs (`lab/workspace/originals/`) and evaluation outputs (`evaluation-r1/`, `evaluation-r2/`, `PureRAW-Photographic-Evaluation-R1.zip`, `PureRAW-Decoder-Evaluation-R2.zip`) remain excluded from Git via `.gitignore`.

## Qualified Decoder Contract (`PureRAW-decoder-v2-r2`, Default in V0.7.2)

Empirically qualified on `rawpy 0.28.0` / `LibRaw 0.22.2` using synthetic Bayer exposure wedges and the 15-capture development cohort (strictly excluding the 6 reserved evaluation captures until after freeze):

1. **Highlight Mode (`highlight_mode = 2`, LibRaw Blend):**
   - Eliminates magenta clipping on BOTH partially-clipped (green-only) and fully-clipped sensor highlights (`partial-clip Oklab chroma: 0.0472 -> 0.0054`, `magenta%: 59.5% -> 0.1%`, `full-clip magenta%: 100% -> 0.0%`).
   - Avoids Mode 0's greenish-yellow boundary fringe on sunlit skin (`#07`) and muddy-grey highlight cap, and avoids Modes `3/5/9`'s persistent partial-clip magenta (`36.5%–37.5%`) and `1.3×–6.1×` latency penalty (`Mode 2` overhead is only `+9.3%`, `1388 ms` vs `1270 ms` on 12MP CPU).
   - Preserves unclipped saturated controls (`#08, #15, #16`) to **`mean Oklab ΔE = 0.00009`** vs Mode 1.
2. **Deterministic Float32 Exposure Normalization (Zero Scene-Guessing):**
   - **WB-headroom rescaling (`max(wb[:3]) / min(wb[:3])`):** Empirically verified to match LibRaw's integer-packing attenuation to within **`0.0003 EV`** across all 9 Experiment-1 real captures and synthetic wedges; applied once in `float32` so highlights `> 1.0` enter Engine 2.0's `C¹` shoulder cleanly.
   - **Single DNG `BaselineExposure` application (`2^BE`):** Proven `BE1/BE0 = 1.00000` across all six LibRaw highlight modes; applied once in `float32` (defensively clamped to `[-4, +4 EV]`), fixing high-ISO indoor captures (`#09 BE=+0.81 EV`, `#21 BE=+0.46 EV`) without altering `BE=0.0` daylight captures.
   - **Exact 1-stop linearity (`2.000×`) preserved.**
3. **Preserved Baseline (`PureRAW-decoder-v2-r1`):**
   - Retained verbatim in `lab/pureraw_lab/decoder_v2.py` (`highlight_mode=1`, no WB/BE rescaling), selectable in the Lab sidebar and directly comparable side-by-side against `v2-r2` in Tab 5 (`Comparison Workspace`), with distinct cache keys.

## Frozen Cohort Validation Results (0.00 User EV, Neutral Profile)
- **Development cohort (14 matched + `#21` unpaired):** Luma MAE vs PureRAW V1.0 JPEG improved from `0.1605` (`max 0.2712`) → **`0.0486` (`max 0.0773`)**.
- **Reserved evaluation cohort (6 matched: `#05, #10, #12, #13, #14, #18`, single frozen pass, zero re-tuning):** Luma MAE vs V1.0 JPEG improved from `0.1365` (`max 0.1742`) → **`0.0346` (`max 0.0570`)** *(note: these 6 appeared in Round 1 visual review and are not claimed to be a blind unseen cohort; a fresh unseen cohort will be collected for final aesthetic validation).*

## Verification & Deliverables
- **Reference Oracle (`python -B research/engine-v2/reference_engine.py`):** Passed unmodified.
- **Automated Tests (`pytest -v tests/`):** **33 / 33 passed** in `9.20s` (including 4 new V0.7.2 regression tests in `lab/tests/test_decoder_v2_qualification.py` covering policy selection, cache separation, WB/BE single application, 1-stop linearity, synthetic highlight continuity, unclipped colour preservation, restrained EV recommendation, and legacy compatibility).
- **Local Astra Review Package (gitignored):** `lab/workspace/outputs/PureRAW-Decoder-Evaluation-R2.zip` (reports, highlight contact sheets, 100% highlight crops, old-vs-new dev & frozen reserved comparison sheets, per-capture JSON diagnostics; zero `.dng` files).
- **GitHub Actions Python CI (`.github/workflows/lab-python.yml`, commit `0eafefe`):** https://github.com/samiulx19/PureRaw/actions/runs/48722091337 (`completed / success`).

## Next Step (Hand-off to Astra)
- With magenta highlight clipping and systematic decoder darkness resolved under `PureRAW-decoder-v2-r2`, Astra can now focus exclusively on refining a distinctive, restrained photographic aesthetic (`PureRAW Signature` differentiation vs `PureRAW Neutral`) on clean linear Rec.2020 inputs.
