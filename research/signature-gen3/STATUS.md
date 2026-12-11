# PureRAW Signature Generation 3.1 — Development Evaluation Complete (Awaiting Human Review)

- **Branch:** `research/signature-gen3` (production `milestone/v0.7.2` @ `0c26ab1`, Astra `codex/signature-gen2` @ `bb3acf5`, and iOS V0.5 untouched).
- **Preserved Baseline:** `G3.0` (`signature_g3_candidates.json`) remains completely intact alongside `G3.1` (`signature_g3_1_candidates.json`).
- **Completed in G3.1:**
  - Full 15-scene G3.0 baseline audit (`g30_baseline_15/`) and `#07` sensor CFA clipping confirmation (`2.15%` clipped at sensor capture).
  - Isolated 4-factor portrait study (`portrait_study/` on `#08` & `#09`).
  - Evidence-guided `G3.1` refinement of `Documentary`, `Classic`, and `Character` (`G3_1_REFINEMENT_NOTES.md`).
  - Full 15-scene `G3.1` technical comparisons, 18 randomized anonymous `G3.0 vs G3.1` sheets + separated reveal key, `-1` to `+1 EV` exposure robustness with 4-stage clipping telemetry, 6 native 100% 12MP crops, and 12 individual full-resolution 12MP JPEGs.
  - Unmodified V2 reference oracle & `verify_g3.py` (both G3.0 and G3.1) passed with zero regressions.
- **Not Yet Performed (Strictly Awaiting Human Review):**
  - Zero reserved captures accessed (`0 / 6`).
  - No profiles frozen yet and no winning profile declared (PureRAW will offer Neutral, Documentary, Classic, and Character).
  - No production Lab or iOS integration performed.
- **Review Package:** `build/PureRAW-Signature-Gen3.1-Development.zip` (excluded from Git).
