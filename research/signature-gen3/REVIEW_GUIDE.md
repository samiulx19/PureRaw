# PureRAW Signature G3.1 — Concise 5-Minute Review Guide (`REVIEW_GUIDE.md`)

You do **not** need to inspect every file in `PureRAW-Signature-Gen3.1-Development.zip`. Follow this quick order on one display at fixed brightness:

1. **Step 1 — Quick 15-Scene Overview (1 minute):**
   - Open `01_g31_dev15_overview_part1_01_to_09.jpg` and `02_g31_dev15_overview_part2_11_to_21.jpg`.
   - Scan all 15 development scenes side-by-side (`Engine 1.0` | `V2 Neutral` | `Old V2 Sig` | `G3.1 Documentary` | `G3.1 Classic` | `G3.1 Character`) for cross-scene consistency, shadow legibility (`#04, #11, #17`), portraits (`#07, #08, #09`), greens (`#15, #16`), and architecture (`#01, #02, #19, #20`).
2. **Step 2 — Anonymous G3.0 vs G3.1 Check (2 minutes):**
   - Open `blind_g30_vs_g31/00_G30_vs_G31_Scorecard.txt` and skim the paired sheets in `blind_g30_vs_g31/` (especially `#04` dark shadows, `#08` portrait, `#15` produce, `#16` greens).
   - Record `Left / Right / Tie` for each profile (`Documentary`, `Classic`, `Character`) to confirm whether G3.1 genuinely improves over G3.0 (if G3.0 wins for any profile, we retain G3.0!).
   - Open `blind_key_open_last/99_G30_vs_G31_Reveal_Key.txt` **last**.
3. **Step 3 — Detailed Pixel, Texture & Exposure Checks (2 minutes):**
   - **Native 100% texture & ISO 500 grain:** `crops_100pct/crop_g31_08_A2C44898.jpg` (skin), `crop_g31_09_7DC59C91.jpg` (ISO 500 grain), `crop_g31_15_5CFC3785.jpg` (produce), and `crop_g31_02_F5820F8F.jpg` (telephoto facade).
   - **Full-resolution 12MP inspection:** `full_res_jpegs/` (`#08, #11, #15, #19` × `Documentary`, `Classic`, `Character`).
   - **Exposure robustness (`-1` to `+1 EV`):** `exposure_robustness/ev_robust_07_13EEC31C.jpg` (sensor-clipped stress test) and `ev_robust_15_5CFC3785.jpg`.
4. **Optional Deep-Dive Files:**
   - `portrait_study/portrait_factors_08_A2C44898.jpg` (independent hue/chroma/density/tone levers on `#08`).
   - `research/signature-gen3/G3_1_REFINEMENT_NOTES.md` (exact parameter table & 4-stage clipping breakdown).
   - `technical_15/` (all 15 individual 6-up comparison sheets).

**Decision Needed After Review:** Tell me for each of the three profiles (`Documentary`, `Classic`, `Character`) whether you approve **G3.1**, prefer keeping **G3.0**, or want one targeted tweak before we freeze the 3 profiles and run the single reserved-cohort validation pass.
