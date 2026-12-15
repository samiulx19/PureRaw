# PureRAW Signature Generation 3.1 — Frozen Reserved-Cohort Validation Complete (Awaiting Human Approval)

- **Branch:** `research/signature-gen3` (production `milestone/v0.7.2` @ `0c26ab1`, Astra `codex/signature-gen2` @ `bb3acf5`, and iOS V0.5 untouched).
- **Frozen Profiles (4 selectable profiles; `G3.1 Documentary` is provisional default):**
  - `V2 Neutral` (`research/engine-v2/experimental_profiles.json`)
  - `G3.1 Documentary`, `G3.1 Classic`, `G3.1 Character` (`research/signature-gen3/signature_g3_1_candidates.json`)
  - Preserved baseline `G3.0` (`signature_g3_candidates.json`) remains completely intact.
- **Hash Lock Verification (`FROZEN_MANIFEST_G3_1.json`):** Pre-validation and post-validation SHA-256 hashes matched byte-for-byte across all **8 / 8** frozen artifacts (`pre_post_hashes_match = true`). Zero frozen parameters were modified.
- **Numerical Verification:** Unmodified V2 reference oracle (`reference_engine.py`) and complete G3.0 + G3.1 verification suite (`verify_g3.py`) PASSED with zero relaxed thresholds.
- **Reserved-Cohort Evaluation:** Single controlled frozen pass completed on all **6 / 6** reserved captures (`#05, #10, #12, #13, #14, #18`) at `0.00 EV` under `PureRAW-decoder-v2-r2`, generating overview, 6 six-way technical sheets, 6 randomized anonymous 4-profile sheets + separated reveal key, 6 native 100% 12MP texture crops, and 24 full-resolution 12MP JPEGs.
- **Desktop Reference 12MP Performance Characterization:**
  - `Wide #12 Documentary`: `16,284 ± 496 ms` E2E (`decode 1,663 ms`, `Guided MC 2,332 ms`, `Oklab 1,605 ms`, `Tone+Color 6,418 ms`, `Gamut 2,959 ms`, `Encode+JPG 1,301 ms`), Peak OS RSS `1,113.7 MB`, bit-exact float32 sRGB across 3 repeats (`max_diff = 0.0`).
  - `Telephoto #13 Classic`: `17,857 ± 423 ms` E2E, Peak OS RSS `1,117.6 MB`, bit-exact float32 sRGB across 3 repeats (`max_diff = 0.0`).
  - Strictly labeled desktop Python CPU reference measurements — zero extrapolated iPhone/A14 claims.
- **Documentation Delivered:** `FROZEN_MANIFEST_G3_1.json`, `RESERVED_VALIDATION_REPORT.md`, `PRODUCTION_INTEGRATION_READINESS.md`, `REVIEW_GUIDE_FROZEN_VALIDATION.md`.
- **Review Package:** `build/PureRAW-Signature-Gen3.1-Frozen-Validation.zip` (excluded from Git).
- **Next Step:** **STOPPED.** Awaiting explicit human approval before any Desktop Lab promotion or native iOS Swift/Metal implementation.
