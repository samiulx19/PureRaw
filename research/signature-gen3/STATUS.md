# PureRAW Signature Generation 3 — Pilot Complete (Pending Human Visual Review)

- **Branch:** `research/signature-gen3` (production `milestone/v0.7.2`, Astra `codex/signature-gen2`, and iOS V0.5 remain untouched).
- **Completed:**
  - Creative diagnosis of Gen 2.1 conservatism (`CREATIVE_DIAGNOSIS.md`).
  - Targeted Gen 3 extensions (`signature_g3.py`: un-choked gating, expanded safe bounds, smooth black anchor, halo-free Guided-Filter microcontrast, optional natural optical falloff & bounded split-tone).
  - Controlled `0×`–`4×` strength sweep and `A`–`E` component ablations on the 5 pilot development captures (`#07, #08, #11, #15, #16`).
  - Native 100% 12MP microcontrast & candidate texture crops (`crops_100pct/`, `microcontrast_guided_100pct/`).
  - Three genuinely differentiated candidate directions (`PureRAW Documentary`, `PureRAW Classic`, `PureRAW Character`) in `signature_g3_candidates.json`, plus anonymous blind sheets (`blind_review/`) with separated key (`blind_key_open_last/99_Reveal_Key.txt`).
  - Numerical regression verification (`verify_g3.py` + unmodified V2 oracle) passed.
- **Not Yet Performed (Intentionally Gated on Human Review):**
  - Full 21-capture rendering.
  - Any access to the 6 reserved evaluation captures (`0 / 6` touched).
  - Any production PureRAW Lab or iOS integration.
- **Review Package:** `build/PureRAW-Signature-Gen3-Pilot.zip` (excluded from Git).
