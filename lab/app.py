"""PureRAW Lab V0.7 — Local Desktop RAW Research Laboratory (Legacy V0.6 & Imaging Engine 2.0).

Binds to 127.0.0.1 only (configured in .streamlit/config.toml) with usage telemetry disabled.
Never modifies original imported DNG files.
"""

from __future__ import annotations

import copy
import json
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import matplotlib
import numpy as np
import streamlit as st

matplotlib.use("Agg")
import matplotlib.pyplot as plt

from pureraw_lab import ENGINE_V2_VERSION, ENGINE_VERSION, SIGNATURE_G31_ENGINE_VERSION, __version__
from pureraw_lab.calibration import (
    load_reference_chart_json,
    run_calibration_evaluation,
    sample_grid_patches,
)
from pureraw_lab.comparison import (
    compare_aligned_images,
    compute_histograms,
    compute_roi_stats,
    create_blind_ab_assignment,
    extract_100_percent_crop,
    sample_pixel,
    save_preference_note,
)
from pureraw_lab.contracts import ENGINE_V2_STAGE_CONTRACTS, STAGE_CONTRACTS
from pureraw_lab.dataset import DatasetInventory, DiscoveredCapture, discover_captures
from pureraw_lab.decoder import DEMOSAIC_ALGORITHMS, libraw_version_string
from pureraw_lab.decoder_v2 import (
    DECODER_POLICIES_V2,
    DECODER_POLICY_V2_R1,
    DECODER_POLICY_V2_R2,
    BoundedV2DecodeCache,
    DecodedRec2020V2,
)
from pureraw_lab.engine_v2 import (
    ENGINE_V2_SCHEMA,
    EV_BOUNDS,
    HIGHLIGHT_FADE_BOUNDS,
    KNEE_BOUNDS,
    LOBE_BOUNDS,
    LOBE_CENTERS_DEG,
    ORIENTATION_OVERRIDE_OPTIONS,
    REC_XYZ_64,
    SAT_BOUNDS_COLOR,
    SHADOW_FADE_BOUNDS,
    SRGB_XYZ_64,
    TONE_BOUNDS,
    EngineV2Recipe,
    V2ValidationError,
    analyze_linear_rec2020_exposure,
    apply_exif_orientation,
    load_v2_experimental_profiles,
    recommend_global_exposure_ev,
    render_v2_rec2020,
    resolve_effective_orientation,
    srgb_encode_v2,
    tone_v2,
)
from pureraw_lab.export import (
    build_labelled_contact_sheet,
    export_jpeg,
    export_png,
    export_render_diagnostics,
    export_tiff_16bit,
    export_v2_render_diagnostics,
    srgb_float_to_uint8,
)
from pureraw_lab.fitting_v2 import fit_pairs_v2, fit_residual_matrix_rec2020
from pureraw_lab.ingestion import HEIF_AVAILABLE, inspect_raw_file, load_reference_image
from pureraw_lab.pipeline import LabPipeline, downsample_linear
from pureraw_lab.recipes import (
    HSL_BANDS,
    IDENTITY_MATRIX_3X3,
    LAB_PRESETS,
    LabRecipe,
    preset_neutral,
)
from pureraw_lab.signature_g31 import (
    DEFAULT_FROZEN_PROFILE_ID,
    FROZEN_PROFILE_SPECS,
    FROZEN_PROFILES_BY_ID,
    FROZEN_PROFILES_BY_NAME,
    FrozenG31Recipe,
    get_frozen_profile_parameters,
    profile_parameters_sha256,
    render_frozen_g31,
    sample_g31_tone_curve,
)
from pureraw_lab.tone import compute_clipping_stats, render_clipping_overlay, sample_curve_for_plot

LAB_ROOT = Path(__file__).resolve().parent
WORKSPACE = LAB_ROOT / "workspace"
ORIGINALS_DIR = WORKSPACE / "originals"
REF_JPEGS_DIR = WORKSPACE / "reference_jpegs"
OUTPUTS_DIR = WORKSPACE / "outputs"
CALIBRATION_DIR = WORKSPACE / "calibration"
RECIPES_DIR = WORKSPACE / "recipes"
NOTES_DIR = WORKSPACE / "notes"

SRGB_TO_REC2020_32 = np.linalg.solve(REC_XYZ_64, SRGB_XYZ_64).astype(np.float32)


def _make_synthetic_test_linear_srgb(height: int = 480, width: int = 720) -> np.ndarray:
    """Built-in synthetic linear sRGB test chart (color patches + smooth grayscale ramp + fine texture)."""
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    img = np.zeros((height, width, 3), dtype=np.float32)

    ramp_h = height // 3
    ramp_x = np.linspace(0.0, 1.35, width, dtype=np.float32)[None, :]
    img[:ramp_h, :, :] = ramp_x[:, :, None]

    patches = [
        (0.24, 0.12, 0.08), (0.55, 0.34, 0.25), (0.14, 0.26, 0.44),
        (0.14, 0.22, 0.09), (0.28, 0.24, 0.48), (0.16, 0.50, 0.44),
        (0.70, 0.24, 0.04), (0.08, 0.14, 0.42), (0.52, 0.09, 0.13),
        (0.18, 0.08, 0.24), (0.36, 0.52, 0.08), (0.78, 0.46, 0.06),
    ]
    mid_top = ramp_h
    mid_bot = (2 * height) // 3
    pw = width // 6
    ph = (mid_bot - mid_top) // 2
    for idx, rgb in enumerate(patches):
        r, c = divmod(idx, 6)
        img[mid_top + r * ph : mid_top + (r + 1) * ph, c * pw : (c + 1) * pw] = rgb

    y_bot = y[mid_bot:, :]
    tex = 0.18 + 0.12 * np.sin(x * 160.0) * np.cos(y_bot * 90.0)
    shadow_fade = np.linspace(0.02, 0.65, width, dtype=np.float32)[None, :]
    bottom_val = np.clip(tex * shadow_fade, 0.002, 0.95)
    img[mid_bot:, :, 0] = bottom_val * 1.02
    img[mid_bot:, :, 1] = bottom_val * 1.00
    img[mid_bot:, :, 2] = bottom_val * 0.96
    return img


def _make_synthetic_test_rec2020(height: int = 480, width: int = 720) -> np.ndarray:
    srgb_lin = _make_synthetic_test_linear_srgb(height, width)
    return (srgb_lin @ SRGB_TO_REC2020_32.T).astype(np.float32)


@st.cache_resource
def get_legacy_pipeline() -> LabPipeline:
    return LabPipeline(max_cached_decodes=3)


@st.cache_resource
def get_v2_decode_cache() -> BoundedV2DecodeCache:
    return BoundedV2DecodeCache(max_entries=3)


def _discover_originals_inventory() -> DatasetInventory:
    ORIGINALS_DIR.mkdir(parents=True, exist_ok=True)
    return discover_captures(ORIGINALS_DIR)


def _list_reference_images() -> list[Path]:
    REF_JPEGS_DIR.mkdir(parents=True, exist_ok=True)
    exts = {".jpg", ".jpeg", ".png", ".tif", ".tiff", ".heic", ".heif"}
    return sorted([p for p in REF_JPEGS_DIR.iterdir() if p.is_file() and p.suffix.lower() in exts])


def _init_session_state() -> None:
    if "engine_mode" not in st.session_state:
        st.session_state.engine_mode = "Imaging Engine 2.0 (Frozen G3.1)"
    if "v2_decoder_policy" not in st.session_state:
        st.session_state.v2_decoder_policy = DECODER_POLICY_V2_R2.policy_id
    if "g31_recipe" not in st.session_state:
        st.session_state.g31_recipe = FrozenG31Recipe(profile_id=DEFAULT_FROZEN_PROFILE_ID)
    if "legacy_recipe" not in st.session_state:
        st.session_state.legacy_recipe = preset_neutral()
    if "v2_recipe" not in st.session_state:
        st.session_state.v2_recipe = load_v2_experimental_profiles()["PureRAW Signature"]
    if "blind_seed" not in st.session_state:
        st.session_state.blind_seed = 42
    if "blind_revealed" not in st.session_state:
        st.session_state.blind_revealed = False


def _plot_histograms(srgb: np.ndarray) -> plt.Figure:
    hists = compute_histograms(srgb, bins=96)
    xs = np.linspace(0.0, 1.0, 96)
    fig, ax = plt.subplots(figsize=(5.5, 2.2), facecolor="#121417")
    ax.set_facecolor("#121417")
    ax.fill_between(xs, hists["luma"], color="#E6E6E6", alpha=0.22, label="Luma")
    ax.plot(xs, hists["red"], color="#FF5C5C", linewidth=1.1, alpha=0.85, label="R")
    ax.plot(xs, hists["green"], color="#52D674", linewidth=1.1, alpha=0.85, label="G")
    ax.plot(xs, hists["blue"], color="#5C9CFF", linewidth=1.1, alpha=0.85, label="B")
    ax.set_xlim(0, 1)
    ax.set_yticks([])
    ax.tick_params(colors="#9AA0A6", labelsize=8)
    for spine in ax.spines.values():
        spine.set_color("#2A2D34")
    ax.legend(loc="upper right", fontsize=7, frameon=False, labelcolor="#D0D4DA", ncol=4)
    fig.tight_layout(pad=0.4)
    return fig


def _plot_legacy_tone_curve(recipe: LabRecipe) -> plt.Figure:
    xs, ys = sample_curve_for_plot(recipe.tone, num_points=256)
    fig, ax = plt.subplots(figsize=(4.4, 3.4), facecolor="#121417")
    ax.set_facecolor("#121417")
    ax.plot([0, 1], [0, 1], "--", color="#444A54", linewidth=1.0, label="Identity")
    ax.plot(xs, ys, color="#E0B870", linewidth=2.2, label="Legacy V0.6 PCHIP")
    ax.set_xlim(0, 1)
    ax.set_ylim(0, 1.02)
    ax.set_xlabel("Input (sRGB perceptual)", color="#9AA0A6", fontsize=8)
    ax.set_ylabel("Output (sRGB)", color="#9AA0A6", fontsize=8)
    ax.grid(color="#23262D", linewidth=0.6)
    ax.tick_params(colors="#9AA0A6", labelsize=8)
    for spine in ax.spines.values():
        spine.set_color("#2A2D34")
    ax.legend(loc="lower right", fontsize=7.5, frameon=False, labelcolor="#D0D4DA")
    fig.tight_layout(pad=0.5)
    return fig


def _plot_v2_tone_curve(recipe: EngineV2Recipe) -> plt.Figure:
    stops = np.linspace(-6.0, 5.0, 256, dtype=np.float64)
    y_in = 0.18 * (2.0 ** stops)
    t_lin = tone_v2(
        y_in,
        grey=recipe.tone.grey,
        slope=recipe.tone.slope,
        toe=recipe.tone.toe,
        shoulder=recipe.tone.shoulder,
        dtype=np.float64,
    )
    t_srgb = srgb_encode_v2(t_lin, dtype=np.float64)
    grey_srgb = float(srgb_encode_v2(np.array([recipe.tone.grey], dtype=np.float64), dtype=np.float64)[0])

    fig, ax = plt.subplots(figsize=(4.6, 3.5), facecolor="#121417")
    ax.set_facecolor("#121417")
    ax.plot(stops, t_srgb, color="#E0B870", linewidth=2.2, label="V2 Display sRGB Code")
    ax.plot(stops, t_lin, color="#7AA2F7", linewidth=1.3, linestyle="--", label="V2 Display Linear Y")
    ax.axvline(0.0, color="#4B5263", linestyle=":", linewidth=1.0)
    ax.scatter([0.0], [grey_srgb], color="#E0B870", s=34, zorder=5, label=f"18% Grey → sRGB {grey_srgb:.4f}")
    ax.set_xlim(-6.0, 5.0)
    ax.set_ylim(0, 1.03)
    ax.set_xlabel("Scene Exposure Relative to 18% Grey (EV stops)", color="#9AA0A6", fontsize=8)
    ax.set_ylabel("Display Output", color="#9AA0A6", fontsize=8)
    ax.grid(color="#23262D", linewidth=0.6)
    ax.tick_params(colors="#9AA0A6", labelsize=8)
    for spine in ax.spines.values():
        spine.set_color("#2A2D34")
    ax.legend(loc="lower right", fontsize=7.2, frameon=False, labelcolor="#D0D4DA")
    fig.tight_layout(pad=0.5)
    return fig


def _plot_g31_tone_curve(profile_id: str) -> plt.Figure:
    stops, t_lin, t_srgb = sample_g31_tone_curve(profile_id)
    mid_idx = int(np.argmin(np.abs(stops)))
    grey_srgb = float(t_srgb[mid_idx])
    spec = FROZEN_PROFILES_BY_ID[profile_id]

    fig, ax = plt.subplots(figsize=(4.6, 3.5), facecolor="#121417")
    ax.set_facecolor("#121417")
    ax.plot(stops, t_srgb, color="#E0B870", linewidth=2.2, label=f"{spec.display_name} sRGB")
    ax.plot(stops, t_lin, color="#7AA2F7", linewidth=1.3, linestyle="--", label="Display Linear Y")
    ax.axvline(0.0, color="#4B5263", linestyle=":", linewidth=1.0)
    ax.scatter([0.0], [grey_srgb], color="#E0B870", s=34, zorder=5, label=f"18% Grey → sRGB {grey_srgb:.4f}")
    ax.set_xlim(-6.0, 5.0)
    ax.set_ylim(0, 1.03)
    ax.set_xlabel("Scene Exposure Relative to 18% Grey (EV stops)", color="#9AA0A6", fontsize=8)
    ax.set_ylabel("Display Output", color="#9AA0A6", fontsize=8)
    ax.grid(color="#23262D", linewidth=0.6)
    ax.tick_params(colors="#9AA0A6", labelsize=8)
    for spine in ax.spines.values():
        spine.set_color("#2A2D34")
    ax.legend(loc="lower right", fontsize=7.2, frameon=False, labelcolor="#D0D4DA")
    fig.tight_layout(pad=0.5)
    return fig


def main() -> None:
    st.set_page_config(
        page_title=f"PureRAW Lab v{__version__}",
        layout="wide",
        initial_sidebar_state="expanded",
    )
    _init_session_state()

    legacy_pipeline = get_legacy_pipeline()
    v2_cache = get_v2_decode_cache()
    v2_profiles = load_v2_experimental_profiles()

    # --- Sidebar ---
    with st.sidebar:
        st.title("PureRAW Lab")
        st.caption(f"v{__version__} · {SIGNATURE_G31_ENGINE_VERSION} · {libraw_version_string()}")
        st.caption("Localhost-only · Offline · Originals read-only")

        st.divider()
        st.subheader("1. Processing Engine")
        engine_choices = [
            "Imaging Engine 2.0 (Frozen G3.1)",
            "Imaging Engine 2.0 (V2 Experimental)",
            "Legacy V0.6",
        ]
        cur_eng_idx = engine_choices.index(st.session_state.engine_mode) if st.session_state.engine_mode in engine_choices else 0
        st.session_state.engine_mode = st.radio(
            "Active engine",
            engine_choices,
            index=cur_eng_idx,
            help="Switch between Frozen G3.1 production profiles, V2 Experimental parameter editor, and Legacy V0.6.",
        )
        is_g31 = st.session_state.engine_mode == "Imaging Engine 2.0 (Frozen G3.1)"
        is_v2_exp = st.session_state.engine_mode == "Imaging Engine 2.0 (V2 Experimental)"
        is_v2 = is_g31 or is_v2_exp
        if is_v2:
            policy_ids = list(DECODER_POLICIES_V2.keys())
            cur_pol_idx = policy_ids.index(st.session_state.v2_decoder_policy) if st.session_state.v2_decoder_policy in policy_ids else 0
            st.session_state.v2_decoder_policy = st.selectbox(
                "V2 Decoder Policy",
                policy_ids,
                index=cur_pol_idx,
                help=(
                    "v2-r2 (default): LibRaw Blend + single WB-headroom & BaselineExposure normalization. "
                    "v2-r1: Original V0.7 Unclip baseline preserved for reproducibility."
                ),
            )
            st.caption(DECODER_POLICIES_V2[st.session_state.v2_decoder_policy].description)

        st.divider()
        st.subheader("2. RAW Source")
        uploaded_dng = st.file_uploader(
            "Import Bayer DNG (saved read-only to workspace/originals)",
            type=["dng"],
        )
        if uploaded_dng is not None:
            ORIGINALS_DIR.mkdir(parents=True, exist_ok=True)
            dest = ORIGINALS_DIR / uploaded_dng.name
            if not dest.exists():
                dest.write_bytes(uploaded_dng.getvalue())
                st.success(f"Imported {uploaded_dng.name}")

        inventory = _discover_originals_inventory()
        label_counts: dict[str, int] = {}
        for cap in inventory.unique_captures:
            label_counts[cap.display_label] = label_counts.get(cap.display_label, 0) + 1

        capture_by_label: dict[str, DiscoveredCapture] = {}
        source_choices = ["Synthetic Reference Test Chart (Built-in)"]
        for cap in inventory.unique_captures:
            lbl = cap.display_label if label_counts[cap.display_label] == 1 else f"{cap.display_label} — {cap.dng_rel_path}"
            capture_by_label[lbl] = cap
            source_choices.append(lbl)

        selected_label = st.selectbox("Active source", source_choices)
        active_capture: DiscoveredCapture | None = capture_by_label.get(selected_label)
        active_dng: Path | None = active_capture.dng_path if active_capture is not None else None
        st.caption(
            f"Recursive scan: {len(inventory.unique_captures)} unique DNGs · "
            f"{inventory.captures_with_jpeg} matched JPEGs · {inventory.captures_with_json} JSON sidecars · "
            f"{inventory.duplicate_file_count} SHA-256 duplicates"
        )

        preview_res = st.select_slider(
            "Interactive preview long edge (px)",
            options=[800, 1200, 1600, 2048],
            value=1200,
        )
        orientation_override = st.selectbox(
            "Orientation override (non-destructive)",
            list(ORIENTATION_OVERRIDE_OPTIONS),
            index=0,
            help="Use when a source DNG carries an incorrect EXIF orientation tag (e.g. portrait-locked capture). Never modifies the original DNG.",
        )

        st.divider()
        if is_g31:
            st.subheader("3. Frozen G3.1 Profiles")
            g31_names = [s.display_name for s in FROZEN_PROFILE_SPECS]
            cur_g31_name = st.session_state.g31_recipe.display_name
            cur_g31_idx = g31_names.index(cur_g31_name) if cur_g31_name in g31_names else 0
            picked_g31 = st.selectbox(
                "Frozen profile (Documentary = provisional default)",
                g31_names,
                index=cur_g31_idx,
            )
            picked_spec = FROZEN_PROFILES_BY_NAME[picked_g31]
            if picked_spec.profile_id != st.session_state.g31_recipe.profile_id:
                st.session_state.g31_recipe.profile_id = picked_spec.profile_id
            st.caption(picked_spec.role_summary)
            st.caption(f"Profile ID: `{picked_spec.profile_id}` · SHA: `{profile_parameters_sha256(picked_spec.profile_id)[:12]}`")
            st.caption(f"V2 decode cache: {len(v2_cache)} entries (hits: {v2_cache.hits}, misses: {v2_cache.misses})")
        elif is_v2_exp:
            st.subheader("3. Engine 2.0 Experimental Profiles")
            prof_names = list(v2_profiles.keys())
            picked_v2 = st.selectbox("Experimental V2 profile", prof_names, index=1 if "PureRAW Signature" in prof_names else 0)
            c1, c2 = st.columns(2)
            if c1.button("Load Profile", width="stretch"):
                st.session_state.v2_recipe = copy.deepcopy(v2_profiles[picked_v2])
                st.rerun()
            if c2.button("Reset Neutral", width="stretch"):
                st.session_state.v2_recipe = copy.deepcopy(v2_profiles["PureRAW Neutral"])
                st.rerun()
            st.caption("Uncalibrated experimental profiles. Identity camera residual active by default.")
            st.caption(f"V2 decode cache: {len(v2_cache)} entries (hits: {v2_cache.hits}, misses: {v2_cache.misses})")
        else:
            st.subheader("3. Legacy V0.6 Presets")
            preset_choice = st.selectbox("Legacy preset", list(LAB_PRESETS.keys()))
            c1, c2 = st.columns(2)
            if c1.button("Load Preset", width="stretch"):
                st.session_state.legacy_recipe = LAB_PRESETS[preset_choice]()
                st.rerun()
            if c2.button("Reset Neutral", width="stretch"):
                st.session_state.legacy_recipe = preset_neutral()
                st.rerun()

    # --- Source Inspection & Cached Decode (reused across all artistic/EV changes) ---
    inspection = None
    source_sha: str | None = None
    decoded_v2: DecodedRec2020V2 | None = None
    decoded_legacy = None

    g31_recipe: FrozenG31Recipe = st.session_state.g31_recipe
    v2_recipe: EngineV2Recipe = st.session_state.v2_recipe
    legacy_recipe: LabRecipe = st.session_state.legacy_recipe

    if active_dng is not None:
        try:
            inspection = inspect_raw_file(
                active_dng,
                sidecar_json_path=active_capture.json_path if active_capture is not None else None,
            )
            source_sha = inspection.sha256
            if is_v2:
                decoded_v2 = v2_cache.get_or_decode(
                    active_dng,
                    source_sha256=source_sha,
                    policy=st.session_state.v2_decoder_policy,
                )
            else:
                decoded_legacy = legacy_pipeline.get_decoded(active_dng, assumptions=legacy_recipe.decoder, half_size=False)
        except Exception as exc:
            st.error(f"Could not inspect/decode {active_dng.name}: {exc}")
            return

    effective_orientation = resolve_effective_orientation(
        decoded_v2.exif_orientation if decoded_v2 is not None else (inspection.orientation if inspection else 1),
        orientation_override,
    )

    active_iso = float(inspection.iso) if (inspection is not None and inspection.iso is not None) else 100.0
    g31_recipe.iso = active_iso
    g31_recipe.decoder_policy_id = st.session_state.v2_decoder_policy
    g31_recipe.orientation_override = orientation_override

    def render_active_g31(rec: FrozenG31Recipe, *, full_res: bool = False) -> Any:
        if decoded_v2 is not None:
            src_arr = decoded_v2.linear_rec2020 if full_res else downsample_linear(decoded_v2.linear_rec2020, preview_res)
            return render_frozen_g31(
                src_arr,
                rec,
                tile_rows=256,
                orientation=effective_orientation,
                decoder_info=decoded_v2.diagnostics_dict(),
            )
        return render_frozen_g31(
            _make_synthetic_test_rec2020(),
            rec,
            tile_rows=256,
            orientation=effective_orientation if orientation_override != "Auto (EXIF)" else 1,
            decoder_info={"decoder_version": "synthetic-rec2020-chart (no DNG loaded)"},
        )

    def render_active_v2(rec: EngineV2Recipe, *, full_res: bool = False) -> Any:
        if decoded_v2 is not None:
            src_arr = decoded_v2.linear_rec2020 if full_res else downsample_linear(decoded_v2.linear_rec2020, preview_res)
            return render_v2_rec2020(
                src_arr,
                rec,
                tile_rows=256,
                dtype=np.float32,
                orientation=effective_orientation,
                decoder_info=decoded_v2.diagnostics_dict(),
            )
        return render_v2_rec2020(
            _make_synthetic_test_rec2020(),
            rec,
            tile_rows=256,
            dtype=np.float32,
            orientation=effective_orientation if orientation_override != "Auto (EXIF)" else 1,
            decoder_info={"decoder_version": "synthetic-rec2020-chart (no DNG loaded)"},
        )

    def _orient_legacy_if_overridden(arr: np.ndarray) -> np.ndarray:
        if orientation_override == "Auto (EXIF)" or inspection is None:
            return arr
        # Legacy LibRaw auto-flipped by inspection.orientation; undo standard 6 (90 CW -> 90 CCW) before applying override
        base = arr
        file_ori = inspection.orientation or 1
        if file_ori == 6:
            base = np.rot90(base, 1).copy()
        elif file_ori == 8:
            base = np.rot90(base, -1).copy()
        elif file_ori == 3:
            base = np.rot90(base, 2).copy()
        return apply_exif_orientation(base, effective_orientation)

    def render_active_legacy(rec: LabRecipe, *, full_res: bool = False) -> Any:
        if active_dng is not None:
            dec = decoded_legacy or legacy_pipeline.get_decoded(active_dng, assumptions=rec.decoder, half_size=False)
            res = legacy_pipeline.process_linear_array(
                dec.linear_rgb,
                recipe=rec,
                decoder_info=dec.diagnostics_dict(),
                preview_max_edge=None if full_res else preview_res,
            )
            if orientation_override != "Auto (EXIF)":
                res.srgb = _orient_legacy_if_overridden(res.srgb)
                res.reference_srgb = _orient_legacy_if_overridden(res.reference_srgb)
                res.output_height, res.output_width = res.srgb.shape[:2]
            return res
        return legacy_pipeline.process_linear_array(
            _make_synthetic_test_linear_srgb(),
            recipe=rec,
            decoder_info={"decoder_version": "synthetic-linear-srgb-chart (no DNG loaded)"},
            preview_max_edge=None,
        )

    tabs = st.tabs([
        "1. RAW Inspector",
        "2. Colour Lab",
        "3. Tone Lab",
        "4. Texture Lab",
        "5. Comparison",
        "6. Calibration & Fitting",
        "7. Recipes & Export",
    ])

    # =========================================================================
    # TAB 1: RAW INSPECTOR
    # =========================================================================
    with tabs[0]:
        st.header("RAW Inspector")
        if inspection is None:
            st.info(
                "No DNG file loaded yet — showing built-in synthetic test chart. "
                "Upload a Bayer DNG in the sidebar to inspect sensor metadata, CFA clipping, and decoder rails."
            )
            preview_srgb = render_active_v2(v2_profiles["PureRAW Neutral"]).srgb if is_v2 else render_active_legacy(preset_neutral()).reference_srgb
            st.image(srgb_float_to_uint8(preview_srgb), caption="Built-in Synthetic Chart (Neutral display)", width="stretch")
        else:
            m1, m2, m3, m4 = st.columns(4)
            m1.metric("Camera", f"{inspection.make or ''} {inspection.model or 'Unknown'}".strip())
            m2.metric("RAW Mosaic", f"{inspection.raw_width} × {inspection.raw_height}")
            m3.metric("CFA / Container", f"{inspection.cfa_pattern} · {inspection.container_bit_depth or '?'}b")
            m4.metric("Exposure", f"ISO {inspection.iso or '—'} · {f'{inspection.exposure_seconds:.4g}s' if inspection.exposure_seconds else '—'}")
            st.caption(inspection.precision_note)

            col_l, col_r = st.columns([1.2, 1.0])
            with col_l:
                if is_v2 and decoded_v2 is not None:
                    neut_res = render_active_v2(v2_profiles["PureRAW Neutral"])
                    st.subheader(f"V2 Neutral Reference ({decoded_v2.decoder_policy_id})")
                    st.image(
                        srgb_float_to_uint8(neut_res.srgb),
                        caption=(
                            f"V2 Neutral (0.0 EV) · {decoded_v2.decoder_policy_id} "
                            f"(Norm {decoded_v2.total_decoder_normalization_ev:+.2f} EV) · "
                            f"Orient {effective_orientation} · Decode {decoded_v2.decode_duration_ms:.1f} ms"
                        ),
                        width="stretch",
                    )

                    exp_rec = recommend_global_exposure_ev(
                        decoded_v2.linear_rec2020,
                        baseline_exposure_ev=inspection.baseline_exposure_ev,
                        decoder_normalized=(decoded_v2.decoder_policy_id == DECODER_POLICY_V2_R2.policy_id),
                    )
                    st.info(exp_rec.rationale)
                    e1, e2, e3, e4 = st.columns(4)
                    e1.metric("Median Linear Y (p50)", f"{exp_rec.stats.percentiles_y['p50']:.4f}")
                    e2.metric("Decoder Norm Applied", f"{decoded_v2.total_decoder_normalization_ev:+.2f} EV")
                    e3.metric("DNG BaselineExposure", f"{inspection.baseline_exposure_ev:+.3f} EV" if inspection.baseline_exposure_ev is not None else "—")
                    e4.metric("Highlight Headroom (p99)", f"{exp_rec.stats.headroom_stops_p99:+.2f} EV")
                    if st.button(f"Apply Experimental EV Suggestion ({exp_rec.recommended_ev:+.2f} EV)"):
                        if is_g31:
                            g31_recipe.ev = exp_rec.recommended_ev
                            g31_recipe.exposure_provenance = f"experimental_global_ev ({exp_rec.recommended_ev:+.2f} EV on {decoded_v2.decoder_policy_id})"
                        else:
                            v2_recipe.exposure.ev = exp_rec.recommended_ev
                            v2_recipe.exposure.provenance = f"experimental_global_ev ({exp_rec.recommended_ev:+.2f} EV on {decoded_v2.decoder_policy_id})"
                        st.rerun()

                    st.markdown("**Separated Clipping, Normalization & Exposure Distribution Diagnostics**")
                    st.json({
                        "decoder_policy_id": decoded_v2.decoder_policy_id,
                        "wb_headroom_scale_applied": round(decoded_v2.wb_headroom_scale_applied, 6),
                        "baseline_exposure_ev_applied": round(decoded_v2.baseline_exposure_ev_applied, 4),
                        "total_decoder_normalization_ev": round(decoded_v2.total_decoder_normalization_ev, 4),
                        "sensor_domain_cfa_clipping_pct": decoded_v2.sensor_clipping_pct,
                        "decoder_rgb_rails_rec2020_pct": decoded_v2.decoder_rails.to_dict(),
                        "linear_rec2020_exposure_stats": exp_rec.stats.to_dict(),
                        "file_exif_orientation": decoded_v2.exif_orientation,
                        "effective_orientation_applied": effective_orientation,
                    })
                else:
                    leg_res = render_active_legacy(legacy_recipe)
                    st.subheader("Legacy V0.6 Reference Linear sRGB Decode")
                    st.image(srgb_float_to_uint8(leg_res.reference_srgb), caption="Legacy V0.6 Reference", width="stretch")
            with col_r:
                st.subheader("Sensor & DNG Metadata")
                st.json({
                    "file_name": inspection.file_name,
                    "dng_rel_path": active_capture.dng_rel_path if active_capture else inspection.file_name,
                    "matched_jpeg_rel_path": active_capture.jpeg_rel_path if active_capture else None,
                    "matched_json_rel_path": active_capture.json_rel_path if active_capture else None,
                    "sha256_duplicates": active_capture.duplicate_rel_paths if active_capture else [],
                    "sha256": inspection.sha256,
                    "lens_model": inspection.lens_model,
                    "dng_version": inspection.dng_version,
                    "baseline_exposure_ev": round(inspection.baseline_exposure_ev, 4) if inspection.baseline_exposure_ev is not None else None,
                    "orientation": inspection.orientation,
                    "black_levels_per_channel": inspection.black_levels_per_channel,
                    "white_level": inspection.white_level,
                    "raw_clipping_per_channel_pct": inspection.raw_clipping_per_channel_pct,
                    "camera_wb_multipliers": inspection.camera_wb_multipliers,
                    "as_shot_neutral": inspection.as_shot_neutral,
                    "color_matrix_1": inspection.color_matrix_1,
                    "color_matrix_2": inspection.color_matrix_2,
                })
                if inspection.sidecar_json:
                    with st.expander("Matched PureRAW JSON Sidecar", expanded=False):
                        st.json(inspection.sidecar_json)

        with st.expander(
            f"Dataset Inventory & SHA-256 Deduplication ({len(inventory.unique_captures)} unique / {inventory.total_dng_files_scanned} scanned)",
            expanded=False,
        ):
            d1, d2, d3, d4 = st.columns(4)
            d1.metric("Unique DNG Captures", len(inventory.unique_captures))
            d2.metric("Matched RAW+JPEG", inventory.captures_with_jpeg)
            d3.metric("Matched JSON Sidecars", inventory.captures_with_json)
            d4.metric("SHA-256 Duplicates", inventory.duplicate_file_count)
            if inventory.duplicate_groups:
                st.warning(
                    f"Detected {inventory.duplicate_file_count} duplicate DNG file(s) across "
                    f"{len(inventory.duplicate_groups)} SHA-256 group(s). Original directory structure preserved read-only."
                )
                st.json([g.to_dict() for g in inventory.duplicate_groups])
            if inventory.unique_captures:
                st.dataframe(
                    [
                        {
                            "Capture ID": c.capture_id,
                            "DNG Path": c.dng_rel_path,
                            "JPEG": "Yes" if c.has_jpeg else "No",
                            "JSON": "Yes" if c.has_json else "No",
                            "Lens": c.lens_name or "—",
                            "ISO": int(round(c.iso)) if c.iso is not None else "—",
                            "Profile": c.sidecar_profile or "—",
                            "Duplicates": len(c.duplicate_rel_paths),
                            "SHA-256 (12)": c.sha256[:12],
                        }
                        for c in inventory.unique_captures
                    ],
                    width="stretch",
                    hide_index=True,
                )
            if st.button("Export Dataset Inventory JSON to workspace/outputs/"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                inv_path = OUTPUTS_DIR / f"dataset-inventory-{ts}.json"
                inv_path.write_text(inventory.to_json(), encoding="utf-8")
                st.success(f"Saved `{inv_path.name}`")

        with st.expander("Engine Stage Contracts"):
            st.json([c.to_dict() for c in (ENGINE_V2_STAGE_CONTRACTS if is_v2 else STAGE_CONTRACTS)])

    # =========================================================================
    # TAB 2: COLOUR LABORATORY
    # =========================================================================
    with tabs[1]:
        st.header(f"Colour Laboratory — {st.session_state.engine_mode}")
        col_ctrl, col_img = st.columns([1.0, 1.3])
        if is_g31:
            with col_ctrl:
                st.info(
                    "Frozen G3.1 production mode delegates verbatim to the hash-locked `signature_g3.py` reference. "
                    "Creative profile parameters are locked to prevent drift; exposure (EV) and profile selection remain live."
                )
                g31_recipe.ev = st.slider("User Exposure (EV)", EV_BOUNDS[0], EV_BOUNDS[1], float(g31_recipe.ev), 0.05, key="g31_ev_color")
                st.caption(f"Active profile: **{g31_recipe.display_name}** (`{g31_recipe.profile_id}`) · ISO {g31_recipe.iso:.0f}")
                with st.expander("Inspect locked frozen profile parameters (read-only)", expanded=False):
                    st.json(get_frozen_profile_parameters(g31_recipe.profile_id))
            with col_img:
                g31_res = render_active_g31(g31_recipe)
                st.image(
                    srgb_float_to_uint8(g31_res.srgb),
                    caption=f"{g31_recipe.display_name} ({g31_recipe.ev:+.2f} EV) · {g31_res.render_time_ms:.1f} ms (frozen float32 tiled)",
                    alt=f"Frozen {g31_recipe.display_name} colour render preview",
                    width="stretch",
                )
                st.pyplot(_plot_histograms(g31_res.srgb), clear_figure=True, alt=f"RGB and luminance histogram for {g31_recipe.display_name}")
        elif is_v2_exp:
            with col_ctrl:
                st.caption("Engine 2.0 uses Oklab periodic chroma lobes + neutral-ray C¹ gamut compression (no second 3×3 creative matrix).")
                v2_recipe.exposure.ev = st.slider("User Exposure (EV)", EV_BOUNDS[0], EV_BOUNDS[1], float(v2_recipe.exposure.ev), 0.05)
                v2_recipe.mono = st.checkbox("Monochrome (unit-sum luminance filter)", value=v2_recipe.mono)
                v2_recipe.knee = st.slider("Gamut Compression Knee", KNEE_BOUNDS[0], KNEE_BOUNDS[1], float(v2_recipe.knee), 0.01)

                if not v2_recipe.mono:
                    if v2_recipe.sat < SAT_BOUNDS_COLOR[0]:
                        v2_recipe.sat = 1.0
                    v2_recipe.sat = st.slider("Global Saturation", SAT_BOUNDS_COLOR[0], SAT_BOUNDS_COLOR[1], float(v2_recipe.sat), 0.01)
                    v2_recipe.shadow_fade = st.slider("Shadow Chroma Fade", SHADOW_FADE_BOUNDS[0], SHADOW_FADE_BOUNDS[1], float(v2_recipe.shadow_fade), 0.01)
                    v2_recipe.highlight_fade = st.slider("Highlight Chroma Fade", HIGHLIGHT_FADE_BOUNDS[0], HIGHLIGHT_FADE_BOUNDS[1], float(v2_recipe.highlight_fade), 0.01)

                    st.markdown("**Periodic Oklab Chroma Lobes (−0.08 … +0.08)**")
                    lobe_labels = ["30° (Red)", "60° (Warm/Skin)", "110° (Yellow)", "145° (Green)", "255° (Blue)"]
                    for i, lbl in enumerate(lobe_labels):
                        v2_recipe.lobes[i] = st.slider(lbl, LOBE_BOUNDS[0], LOBE_BOUNDS[1], float(v2_recipe.lobes[i]), 0.005, key=f"v2_lobe_{i}")
                else:
                    st.caption(f"Monochrome weights (sum = {sum(v2_recipe.mono_weights):.3f}): R={v2_recipe.mono_weights[0]:.2f}, G={v2_recipe.mono_weights[1]:.2f}, B={v2_recipe.mono_weights[2]:.2f}")

            with col_img:
                v2_res = render_active_v2(v2_recipe)
                st.image(srgb_float_to_uint8(v2_res.srgb), caption=f"{v2_recipe.profile_name} · {v2_res.render_time_ms:.1f} ms (float32 tiled)", width="stretch")
                st.pyplot(_plot_histograms(v2_res.srgb), clear_figure=True)
        else:
            with col_ctrl:
                legacy_recipe.exposure.exposure_ev = st.slider("Exposure (EV)", -3.0, 3.0, float(legacy_recipe.exposure.exposure_ev), 0.05)
                legacy_recipe.color.monochrome = st.checkbox("Monochrome", value=legacy_recipe.color.monochrome)
                legacy_recipe.color.temperature_shift = st.slider("Temp shift", -1.0, 1.0, float(legacy_recipe.color.temperature_shift), 0.02)
                legacy_recipe.color.tint_shift = st.slider("Tint shift", -1.0, 1.0, float(legacy_recipe.color.tint_shift), 0.02)
                if not legacy_recipe.color.monochrome:
                    legacy_recipe.color.saturation = st.slider("Saturation", -1.0, 1.0, float(legacy_recipe.color.saturation), 0.02)
                    legacy_recipe.color.vibrance = st.slider("Vibrance", -1.0, 1.0, float(legacy_recipe.color.vibrance), 0.02)
            with col_img:
                leg_res = render_active_legacy(legacy_recipe)
                st.image(srgb_float_to_uint8(leg_res.srgb), caption=f"Legacy V0.6 · {leg_res.total_duration_ms:.1f} ms", width="stretch")
                st.pyplot(_plot_histograms(leg_res.srgb), clear_figure=True)

    # =========================================================================
    # TAB 3: TONE LABORATORY
    # =========================================================================
    with tabs[2]:
        st.header(f"Tone Laboratory — {st.session_state.engine_mode}")
        tc_l, tc_r = st.columns([1.0, 1.3])
        if is_g31:
            with tc_l:
                g31_recipe.ev = st.slider("User Exposure (EV)", EV_BOUNDS[0], EV_BOUNDS[1], float(g31_recipe.ev), 0.05, key="g31_ev_tone")
                show_clip_g31 = st.checkbox("Overlay display clipping (red/blue)", value=False, key="g31_clip")
                stops_g, _, t_srgb_g = sample_g31_tone_curve(g31_recipe.profile_id)
                grey_srgb_g = float(t_srgb_g[int(np.argmin(np.abs(stops_g)))])
                st.metric("18% Scene Grey → Display sRGB Code", f"{grey_srgb_g:.4f} ({int(round(grey_srgb_g * 255))}/255)")
                st.pyplot(_plot_g31_tone_curve(g31_recipe.profile_id), clear_figure=True, alt=f"Frozen {g31_recipe.display_name} photographic tone curve")
            with tc_r:
                g31_res = render_active_g31(g31_recipe)
                disp = render_clipping_overlay(g31_res.srgb) if show_clip_g31 else g31_res.srgb
                clip = compute_clipping_stats(g31_res.srgb)
                st.image(
                    srgb_float_to_uint8(disp),
                    caption=f"{g31_recipe.display_name} Tone Render · {g31_res.render_time_ms:.1f} ms",
                    alt=f"{g31_recipe.display_name} tone preview with optional clipping overlay",
                    width="stretch",
                )
                c1, c2, c3 = st.columns(3)
                c1.metric("Display Highlight ≥99.6%", f"{clip.highlight_clipped_pct:.3f}%")
                c2.metric("Display Shadow ≤0.4%", f"{clip.shadow_clipped_pct:.3f}%")
                c3.metric("Linear Input Y > 1.0", f"{g31_res.clipping_telemetry['linear_input_y_gt_1_pct']:.3f}%")
        elif is_v2_exp:
            with tc_l:
                v2_recipe.tone.grey = st.slider("Middle-Grey Placement (g)", TONE_BOUNDS["grey"][0], TONE_BOUNDS["grey"][1], float(v2_recipe.tone.grey), 0.005)
                v2_recipe.tone.slope = st.slider("Midtone Log Slope (s)", TONE_BOUNDS["slope"][0], TONE_BOUNDS["slope"][1], float(v2_recipe.tone.slope), 0.01)
                v2_recipe.tone.toe = st.slider("Shadow Toe Exponent (p)", TONE_BOUNDS["toe"][0], TONE_BOUNDS["toe"][1], float(v2_recipe.tone.toe), 0.01)
                v2_recipe.tone.shoulder = st.slider("Highlight Shoulder Exponent (h)", TONE_BOUNDS["shoulder"][0], TONE_BOUNDS["shoulder"][1], float(v2_recipe.tone.shoulder), 0.02)
                show_clip_v2 = st.checkbox("Overlay display clipping (red/blue)", value=False, key="v2_clip")

                grey_srgb = float(srgb_encode_v2(np.array([v2_recipe.tone.grey], dtype=np.float64), dtype=np.float64)[0])
                st.metric("18% Scene Grey → Display sRGB Code", f"{grey_srgb:.4f} ({int(round(grey_srgb * 255))}/255)")
                st.pyplot(_plot_v2_tone_curve(v2_recipe), clear_figure=True)
            with tc_r:
                v2_res = render_active_v2(v2_recipe)
                disp = render_clipping_overlay(v2_res.srgb) if show_clip_v2 else v2_res.srgb
                clip = compute_clipping_stats(v2_res.srgb)
                st.image(srgb_float_to_uint8(disp), caption=f"V2 C¹ Tone Render · {v2_res.render_time_ms:.1f} ms", width="stretch")
                c1, c2, c3 = st.columns(3)
                c1.metric("Display Highlight ≥99.6%", f"{clip.highlight_clipped_pct:.3f}%")
                c2.metric("Display Shadow ≤0.4%", f"{clip.shadow_clipped_pct:.3f}%")
                c3.metric("Nonpositive-Y Pixels", f"{v2_res.nonpositive_y_count}")
        else:
            with tc_l:
                legacy_recipe.tone.black_point = st.slider("Black point", 0.0, 0.15, float(legacy_recipe.tone.black_point), 0.005)
                legacy_recipe.tone.white_point = st.slider("White point", 0.85, 1.0, float(legacy_recipe.tone.white_point), 0.005)
                legacy_recipe.tone.shadows = st.slider("Shadows", -0.5, 0.5, float(legacy_recipe.tone.shadows), 0.02)
                legacy_recipe.tone.midtone_contrast = st.slider("Midtone contrast", -0.5, 0.5, float(legacy_recipe.tone.midtone_contrast), 0.02)
                legacy_recipe.tone.highlight_compression = st.slider("Highlight compression", 0.0, 1.0, float(legacy_recipe.tone.highlight_compression), 0.02)
                legacy_recipe.tone.s_curve_strength = st.slider("S-curve", 0.0, 0.5, float(legacy_recipe.tone.s_curve_strength), 0.02)
                st.pyplot(_plot_legacy_tone_curve(legacy_recipe), clear_figure=True)
            with tc_r:
                leg_res = render_active_legacy(legacy_recipe)
                st.image(srgb_float_to_uint8(leg_res.srgb), caption=f"Legacy V0.6 Tone · {leg_res.total_duration_ms:.1f} ms", width="stretch")

    # =========================================================================
    # TAB 4: TEXTURE LABORATORY
    # =========================================================================
    with tabs[3]:
        st.header(f"Texture Laboratory — {st.session_state.engine_mode}")
        tx_l, tx_r = st.columns([1.0, 1.4])
        if is_g31:
            with tx_l:
                st.info(
                    "G3.1 creative profiles apply frozen edge-preserving Guided-Filter microcontrast "
                    "(r_lo=2, r_hi=18 @ 4032px, zero step overshoot) with ISO-aware gating. V2 Neutral has zero spatial processing."
                )
                crop_x = st.slider("100% Crop X", 0.0, 1.0, 0.5, 0.02, key="g31_cx")
                crop_y = st.slider("100% Crop Y", 0.0, 1.0, 0.5, 0.02, key="g31_cy")
                crop_sz = st.select_slider("Crop size (native px)", options=[256, 384, 512], value=384, key="g31_csz")
            with tx_r:
                full_g31 = render_active_g31(g31_recipe, full_res=True)
                neut_rec = FrozenG31Recipe(profile_id="pureraw.v2.neutral", ev=g31_recipe.ev, iso=g31_recipe.iso, decoder_policy_id=g31_recipe.decoder_policy_id)
                full_neut = render_active_g31(neut_rec, full_res=True)
                c_neut, box = extract_100_percent_crop(full_neut.srgb, crop_x, crop_y, crop_size=crop_sz)
                c_act, _ = extract_100_percent_crop(full_g31.srgb, crop_x, crop_y, crop_size=crop_sz)
                cc1, cc2 = st.columns(2)
                cc1.image(srgb_float_to_uint8(c_neut), caption=f"V2 Neutral (Zero Spatial) {box}", alt="100 percent native crop of V2 Neutral", width="stretch")
                cc2.image(srgb_float_to_uint8(c_act), caption=f"{g31_recipe.display_name} {box}", alt=f"100 percent native crop of {g31_recipe.display_name}", width="stretch")
        elif is_v2_exp:
            with tx_l:
                st.info("Per ENGINE_SPEC.md §5, all V2 default profiles use AHD with zero added grain, zero sharpening, and zero spatial NR.")
                v2_recipe.optional_texture.flat_chroma_nr_enabled = st.checkbox(
                    "Experimental §5 flat-region chroma NR (10% blend, σ=0.7px)",
                    value=v2_recipe.optional_texture.flat_chroma_nr_enabled,
                )
                v2_recipe.optional_texture.subtle_sharpen_enabled = st.checkbox(
                    "Experimental §5 subtle edge sharpen (8%, ±1/255 cap, Y'≥0.10)",
                    value=v2_recipe.optional_texture.subtle_sharpen_enabled,
                )
                crop_x = st.slider("100% Crop X", 0.0, 1.0, 0.5, 0.02, key="v2_cx")
                crop_y = st.slider("100% Crop Y", 0.0, 1.0, 0.5, 0.02, key="v2_cy")
                crop_sz = st.select_slider("Crop size (native px)", options=[256, 384, 512], value=384, key="v2_csz")
            with tx_r:
                full_v2_base = render_active_v2(
                    copy.deepcopy(v2_recipe),
                    full_res=True,
                )
                no_tex = copy.deepcopy(v2_recipe)
                no_tex.optional_texture.flat_chroma_nr_enabled = False
                no_tex.optional_texture.subtle_sharpen_enabled = False
                full_v2_clean = render_active_v2(no_tex, full_res=True)

                c_clean, box = extract_100_percent_crop(full_v2_clean.srgb, crop_x, crop_y, crop_size=crop_sz)
                c_exp, _ = extract_100_percent_crop(full_v2_base.srgb, crop_x, crop_y, crop_size=crop_sz)
                cc1, cc2 = st.columns(2)
                cc1.image(srgb_float_to_uint8(c_clean), caption=f"Baseline (Zero Spatial Processing) {box}", width="stretch")
                cc2.image(srgb_float_to_uint8(c_exp), caption=f"Active V2 Render {box}", width="stretch")
        else:
            with tx_l:
                algos = list(DEMOSAIC_ALGORITHMS.keys())
                cur_idx = algos.index(legacy_recipe.decoder.demosaic_algorithm) if legacy_recipe.decoder.demosaic_algorithm in algos else 0
                legacy_recipe.decoder.demosaic_algorithm = st.selectbox("LibRaw Demosaic", algos, index=cur_idx)
                legacy_recipe.detail.sharpening_amount = st.slider("Sharpening", 0.0, 1.0, float(legacy_recipe.detail.sharpening_amount), 0.02)
                legacy_recipe.detail.luminance_nr = st.slider("Luminance NR", 0.0, 1.0, float(legacy_recipe.detail.luminance_nr), 0.02)
                legacy_recipe.detail.chroma_nr = st.slider("Chroma NR", 0.0, 1.0, float(legacy_recipe.detail.chroma_nr), 0.02)
                legacy_recipe.detail.grain_amount = st.slider("Grain", 0.0, 1.0, float(legacy_recipe.detail.grain_amount), 0.02)
                crop_x = st.slider("100% Crop X", 0.0, 1.0, 0.5, 0.02)
                crop_y = st.slider("100% Crop Y", 0.0, 1.0, 0.5, 0.02)
            with tx_r:
                full_leg = render_active_legacy(legacy_recipe, full_res=True)
                c_ref, box = extract_100_percent_crop(full_leg.reference_srgb, crop_x, crop_y, crop_size=384)
                c_exp, _ = extract_100_percent_crop(full_leg.srgb, crop_x, crop_y, crop_size=384)
                cc1, cc2 = st.columns(2)
                cc1.image(srgb_float_to_uint8(c_ref), caption=f"Legacy Reference {box}", width="stretch")
                cc2.image(srgb_float_to_uint8(c_exp), caption=f"Legacy Experimental {box}", width="stretch")

    # =========================================================================
    # TAB 5: COMPARISON & BLIND A/B WORKSPACE
    # =========================================================================
    with tabs[4]:
        st.header("Comparison Workspace")
        candidate_options = [
            "G3.1: Active Frozen Profile",
            "G3.1: Documentary (Provisional Default)",
            "G3.1: Classic",
            "G3.1: Character",
            "V2: PureRAW Neutral",
            "V2: PureRAW Monochrome",
            "V2: Active Experimental Recipe",
            "V2: PureRAW Signature (Old V2)",
            "V2: Old Baseline Decoder (v2-r1 Neutral)",
            "V2: Qualified Decoder (v2-r2 Neutral)",
            "Legacy V0.6: Active Recipe",
            "Matched / Imported Camera JPEG Reference",
        ]
        c_sel_a, c_sel_b, c_mode = st.columns([1.2, 1.2, 1.0])
        left_choice = c_sel_a.selectbox("Left Candidate", candidate_options, index=4)
        right_choice = c_sel_b.selectbox("Right Candidate", candidate_options, index=1)
        blind_mode = c_mode.checkbox("Blind Randomized A/B", value=False)

        ref_img_arr: np.ndarray | None = None
        ref_img_label = "Matched / Imported Camera Reference"
        if "Matched / Imported Camera JPEG Reference" in (left_choice, right_choice):
            ref_choices: list[tuple[str, Path]] = []
            if active_capture is not None and active_capture.jpeg_path is not None:
                prof_suffix = f" · {active_capture.sidecar_profile}" if active_capture.sidecar_profile else ""
                ref_choices.append((f"Auto-matched: {active_capture.jpeg_rel_path}{prof_suffix}", active_capture.jpeg_path))
            up_ref = st.file_uploader("Upload additional camera JPEG / HEIC reference", type=["jpg", "jpeg", "png", "heic", "heif"])
            if up_ref is not None:
                REF_JPEGS_DIR.mkdir(parents=True, exist_ok=True)
                (REF_JPEGS_DIR / up_ref.name).write_bytes(up_ref.getvalue())
            for rp in _list_reference_images():
                ref_choices.append((f"workspace/reference_jpegs/{rp.name}", rp))
            if ref_choices:
                ref_map = {lbl: path for lbl, path in ref_choices}
                ref_pick = st.selectbox("Reference image", [lbl for lbl, _ in ref_choices])
                ref_img_arr, _ = load_reference_image(ref_map[ref_pick])
                if ref_img_arr is not None and max(ref_img_arr.shape[:2]) > preview_res:
                    ref_img_arr = downsample_linear(ref_img_arr, preview_res)
                ref_img_label = ref_pick

        active_ev = float(g31_recipe.ev if is_g31 else v2_recipe.exposure.ev)

        def build_candidate(choice: str) -> tuple[np.ndarray | None, str]:
            if choice == "G3.1: Active Frozen Profile":
                r = render_active_g31(g31_recipe)
                return r.srgb, f"{g31_recipe.display_name} ({g31_recipe.ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
            g31_choice_map = {
                "G3.1: Documentary (Provisional Default)": "pureraw.g3_1.documentary",
                "G3.1: Classic": "pureraw.g3_1.classic",
                "G3.1: Character": "pureraw.g3_1.character",
            }
            if choice in g31_choice_map:
                rec = FrozenG31Recipe(
                    profile_id=g31_choice_map[choice],
                    ev=active_ev,
                    iso=active_iso,
                    decoder_policy_id=st.session_state.v2_decoder_policy,
                    orientation_override=orientation_override,
                )
                r = render_active_g31(rec)
                return r.srgb, f"{rec.display_name} ({active_ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
            if choice == "V2: Active Experimental Recipe":
                r = render_active_v2(v2_recipe)
                return r.srgb, f"V2 Experimental ({v2_recipe.profile_name}) · {r.render_time_ms:.1f} ms"
            if choice == "V2: PureRAW Neutral":
                rec = copy.deepcopy(v2_profiles["PureRAW Neutral"])
                rec.exposure.ev = active_ev
                r = render_active_v2(rec)
                return r.srgb, f"V2 Neutral ({active_ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
            if choice == "V2: PureRAW Signature (Old V2)":
                rec = copy.deepcopy(v2_profiles["PureRAW Signature"])
                rec.exposure.ev = active_ev
                r = render_active_v2(rec)
                return r.srgb, f"Old V2 Signature ({active_ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
            if choice == "V2: PureRAW Monochrome":
                rec = copy.deepcopy(v2_profiles["PureRAW Monochrome"])
                rec.exposure.ev = active_ev
                r = render_active_v2(rec)
                return r.srgb, f"V2 Monochrome ({active_ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
            if choice in ("V2: Old Baseline Decoder (v2-r1 Neutral)", "V2: Qualified Decoder (v2-r2 Neutral)"):
                pol = DECODER_POLICY_V2_R1 if "v2-r1" in choice else DECODER_POLICY_V2_R2
                rec = copy.deepcopy(v2_profiles["PureRAW Neutral"])
                rec.exposure.ev = active_ev
                if active_dng is not None:
                    dec_cmp = v2_cache.get_or_decode(active_dng, source_sha256=source_sha, policy=pol)
                    src_cmp = downsample_linear(dec_cmp.linear_rec2020, preview_res)
                    r = render_v2_rec2020(src_cmp, rec, tile_rows=256, dtype=np.float32, orientation=effective_orientation, decoder_info=dec_cmp.diagnostics_dict())
                    return r.srgb, f"{pol.policy_id} (Norm {dec_cmp.total_decoder_normalization_ev:+.2f} EV) · {r.render_time_ms:.1f} ms"
                r = render_active_v2(rec)
                return r.srgb, f"{pol.policy_id} (Synthetic Chart)"
            if choice == "Legacy V0.6: Active Recipe":
                r = render_active_legacy(legacy_recipe)
                return r.srgb, f"Legacy V0.6 ({legacy_recipe.profile_name}) · {r.total_duration_ms:.1f} ms"
            return ref_img_arr, ref_img_label

        img_left, lbl_left = build_candidate(left_choice)
        img_right, lbl_right = build_candidate(right_choice)

        if img_left is not None and img_right is not None:
            if blind_mode:
                assignment = create_blind_ab_assignment(st.session_state.blind_seed)
                show_a = img_left if assignment["A"] == "reference" else img_right
                show_b = img_right if assignment["A"] == "reference" else img_left
                actual_a = left_choice if assignment["A"] == "reference" else right_choice
                actual_b = right_choice if assignment["A"] == "reference" else left_choice
                ba, bb = st.columns(2)
                ba.image(srgb_float_to_uint8(show_a), caption="Candidate A", width="stretch")
                bb.image(srgb_float_to_uint8(show_b), caption="Candidate B", width="stretch")
                pref = st.radio("Preference", ["A", "B", "Tie"], horizontal=True)
                note_txt = st.text_input("Notes (saved to workspace/notes/)")
                b1, b2, b3 = st.columns(3)
                if b1.button("Record Blind Vote"):
                    saved = save_preference_note(
                        NOTES_DIR, selected_label, source_sha,
                        {"A": actual_a, "B": actual_b}, pref,
                        f"{actual_a} vs {actual_b}", note_txt,
                    )
                    st.session_state.blind_revealed = True
                    st.success(f"Saved {saved.name}")
                if b2.button("Reveal"):
                    st.session_state.blind_revealed = True
                if b3.button("Re-randomize"):
                    st.session_state.blind_seed += 1
                    st.session_state.blind_revealed = False
                    st.rerun()
                if st.session_state.blind_revealed:
                    st.info(f"A = **{actual_a}** · B = **{actual_b}**")
            else:
                sync_crop = st.checkbox("Synchronized 100% crop inspection", value=False, key="cmp_sync_crop")
                disp_left, disp_right = img_left, img_right
                if sync_crop:
                    sc1, sc2, sc3 = st.columns(3)
                    scx = sc1.slider("Crop X", 0.0, 1.0, 0.5, 0.02, key="cmp_cx")
                    scy = sc2.slider("Crop Y", 0.0, 1.0, 0.5, 0.02, key="cmp_cy")
                    scsz = sc3.select_slider("Crop px", [256, 384, 512], value=384, key="cmp_csz")
                    disp_left, _ = extract_100_percent_crop(img_left, scx, scy, crop_size=scsz)
                    disp_right, _ = extract_100_percent_crop(img_right, scx, scy, crop_size=scsz)
                ca, cb = st.columns(2)
                ca.image(srgb_float_to_uint8(disp_left), caption=lbl_left, width="stretch")
                cb.image(srgb_float_to_uint8(disp_right), caption=lbl_right, width="stretch")
                align = compare_aligned_images(img_left, img_right)
                if align.comparable:
                    st.caption(f"Aligned numeric difference — MAE: {align.mae} · RMSE: {align.rmse} · Max |Δ|: {align.max_abs_diff}")
                else:
                    for w in align.warnings:
                        st.warning(w)
        else:
            st.info("Upload a camera JPEG reference to compare against Engine 2.0 or Legacy V0.6.")

        st.divider()
        with st.expander("Exposure Bracket Comparison & Labelled Contact Sheets"):
            br_profile = st.selectbox("Profile for exposure bracket", list(v2_profiles.keys()), index=0, key="br_prof")
            ev_stops = [0.0, 0.457, 0.5, 1.0, 1.5, 2.0]
            b_col1, b_col2 = st.columns(2)
            if b_col1.button("Export Exposure Bracket Contact Sheet (0 to +2.0 EV)"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                stem = active_dng.stem if active_dng else "synthetic_chart"
                panels = []
                for ev_val in ev_stops:
                    r_tmp = copy.deepcopy(v2_profiles[br_profile])
                    r_tmp.exposure.ev = ev_val
                    out_tmp = render_active_v2(r_tmp, full_res=False)
                    lbl = f"{br_profile} | {ev_val:+.3g} EV" + (" (BaselineExp)" if abs(ev_val - 0.457) < 0.01 else "")
                    panels.append((out_tmp.srgb, lbl))
                sheet = build_labelled_contact_sheet(
                    panels, cols=3, tile_max_edge=800,
                    title=f"PureRAW V2 Exposure Bracket - {stem} - Orient {effective_orientation}",
                )
                out_p = export_jpeg(sheet, OUTPUTS_DIR / f"{stem}-exposure-bracket-{ts}.jpg", quality=95, protected_source=active_dng)
                st.image(srgb_float_to_uint8(sheet), caption=f"Saved {out_p.name}", width="stretch")
                st.success(f"Exported contact sheet: `{out_p}`")
            if b_col2.button("Export Profile Comparison Sheet (Matched JPEG / V2 Neutral / Signature / Mono)"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                stem = active_dng.stem if active_dng else "synthetic_chart"
                ev_cur = float(v2_recipe.exposure.ev)
                panels = []
                if active_capture is not None and active_capture.jpeg_path is not None:
                    matched_arr, _ = load_reference_image(active_capture.jpeg_path)
                    prof_lbl = active_capture.sidecar_profile or "Original"
                    panels.append((matched_arr, f"Matched Capture JPEG ({prof_lbl})"))
                for pname in ("PureRAW Neutral", "PureRAW Signature", "PureRAW Monochrome"):
                    r_tmp = copy.deepcopy(v2_profiles[pname])
                    r_tmp.exposure.ev = ev_cur
                    panels.append((render_active_v2(r_tmp, full_res=False).srgb, f"V2 {pname} ({ev_cur:+.2f} EV)"))
                if len(panels) < 4:
                    leg_tmp = copy.deepcopy(legacy_recipe)
                    leg_tmp.exposure.exposure_ev = ev_cur
                    panels.append((render_active_legacy(leg_tmp, full_res=False).srgb, f"Legacy V0.6 ({ev_cur:+.2f} EV)"))
                sheet = build_labelled_contact_sheet(
                    panels, cols=2, tile_max_edge=900,
                    title=f"PureRAW Profile Comparison - {stem} - {ev_cur:+.2f} EV",
                )
                out_p = export_jpeg(sheet, OUTPUTS_DIR / f"{stem}-profile-comparison-{ts}.jpg", quality=95, protected_source=active_dng)
                st.image(srgb_float_to_uint8(sheet), caption=f"Saved {out_p.name}", width="stretch")
                st.success(f"Exported profile comparison sheet: `{out_p}`")

    # =========================================================================
    # TAB 6: CALIBRATION & REFERENCE FITTING (ENGINE_SPEC §2 + REFERENCE_FITTING.md)
    # =========================================================================
    with tabs[5]:
        st.header("Scientific Calibration & Reference Fitting")
        st.caption(
            "Explicitly separates decoder-relative residual colour correction, sensor-space calibration, "
            "training vs held-out chart error, and creative photographic preference. Identity residual remains active until qualified."
        )

        sub_cal, sub_fit = st.tabs(["Decoder-Relative Residual Matrix (Train vs Held-Out)", "Paired-Reference Look Fitting (fit_pairs)"])

        with sub_cal:
            st.markdown(
                "Upload separate **Training Chart JSON** and **Held-Out Chart JSON** (`{\"measured_rec2020\": [[...]], \"target_rec2020\": [[...]], \"neutral_mask\": [bool, ...]}`) "
                "to run `fit_residual_matrix_rec2020` with Huber(δ=0.02) + 0.001·‖D‖² regularization and provisional qualification gating."
            )
            c_tr, c_ho = st.columns(2)
            tr_file = c_tr.file_uploader("Training split chart JSON", type=["json"], key="v2_tr_cal")
            ho_file = c_ho.file_uploader("Independent held-out chart JSON", type=["json"], key="v2_ho_cal")
            if tr_file is not None and ho_file is not None:
                try:
                    tr_d = json.loads(tr_file.getvalue().decode("utf-8"))
                    ho_d = json.loads(ho_file.getvalue().decode("utf-8"))
                    cal = fit_residual_matrix_rec2020(
                        tr_d["measured_rec2020"],
                        tr_d["target_rec2020"],
                        ho_d["measured_rec2020"],
                        ho_d["target_rec2020"],
                        train_neutral_mask=tr_d.get("neutral_mask"),
                        heldout_neutral_mask=ho_d.get("neutral_mask"),
                        camera_model=inspection.model if inspection else "Uploaded",
                    )
                    m1, m2, m3, m4 = st.columns(4)
                    m1.metric("Held-Out Mean ΔE00 (ID)", f"{cal.heldout_identity.mean_de00:.2f}")
                    m2.metric("Held-Out Mean ΔE00 (Fit)", f"{cal.heldout_fitted.mean_de00:.2f}")
                    m3.metric("Condition Number", f"{cal.condition_number:.3f}")
                    m4.metric("Qualified?", "YES" if cal.qualified_for_activation else "NO (Keep Identity)")
                    for note in cal.qualification_notes:
                        st.caption(f"• {note}")
                    st.json(cal.to_dict())
                except Exception as exc:
                    st.error(f"Residual calibration failed: {exc}")

        with sub_fit:
            st.markdown(
                "Upload a pre-aligned, masked tile archive (`.npz` with `scene_rgb`, `target_linear`, `scene_ids` plus optional `heldout_scene_rgb`, `heldout_target_linear`) "
                "per `research/engine-v2/REFERENCE_FITTING.md`."
            )
            fit_mode = st.radio("Fitting scope", ["Tone + Colour (10 params)", "Tone Only (4 params)"], horizontal=True)
            npz_up = st.file_uploader("Upload prepared tiles (.npz)", type=["npz"], key="v2_fit_npz")
            if npz_up is not None:
                try:
                    import io

                    with np.load(io.BytesIO(npz_up.getvalue()), allow_pickle=False) as d:
                        fitted_rec, fit_rep = fit_pairs_v2(
                            d["scene_rgb"],
                            d["target_linear"],
                            d["scene_ids"],
                            v2_profiles["PureRAW Neutral"],
                            fit_color=(fit_mode.startswith("Tone +")),
                            heldout_scene_rgb=d["heldout_scene_rgb"] if "heldout_scene_rgb" in d else None,
                            heldout_target_linear=d["heldout_target_linear"] if "heldout_target_linear" in d else None,
                        )
                    st.success(f"Fit complete ({fit_rep.mode}): Mean Oklab {fit_rep.mean_oklab_before:.6f} → {fit_rep.mean_oklab_after:.6f}")
                    st.json(json.loads(fit_rep.to_json()))
                except Exception as exc:
                    st.error(f"Pair fitting failed: {exc}")

    # =========================================================================
    # TAB 7: RECIPES & COLOUR-MANAGED FULL-RESOLUTION EXPORT
    # =========================================================================
    with tabs[6]:
        st.header(f"Recipes & Export — {st.session_state.engine_mode}")
        if is_g31:
            st.caption(
                f"Active frozen profile: **{g31_recipe.display_name}** (`{g31_recipe.profile_id}`) · "
                f"EV {g31_recipe.ev:+.2f} · Decoder `{g31_recipe.decoder_policy_id}`"
            )
            rc1, rc2 = st.columns(2)
            if rc1.button("Save Frozen G3.1 Recipe JSON to workspace/recipes/"):
                RECIPES_DIR.mkdir(parents=True, exist_ok=True)
                safe = g31_recipe.profile_id.replace(".", "_")
                out_r = RECIPES_DIR / f"{safe}.g31.json"
                g31_recipe.save(out_r)
                st.success(f"Saved {out_r}")
            up_g31 = rc2.file_uploader("Import Recipe JSON (Frozen G3.1 or Legacy V2)", type=["json"], key="import_g31_json")
            if up_g31 is not None:
                raw_txt = up_g31.getvalue().decode("utf-8")
                try:
                    parsed = json.loads(raw_txt)
                    if parsed.get("schema_version") == g31_recipe.schema_version:
                        st.session_state.g31_recipe = FrozenG31Recipe.from_dict(parsed)
                        st.success("Imported & verified Frozen G3.1 recipe!")
                        st.rerun()
                    else:
                        st.session_state.v2_recipe = EngineV2Recipe.from_json(raw_txt)
                        st.session_state.engine_mode = "Imaging Engine 2.0 (V2 Experimental)"
                        st.success("Imported backward-compatible Engine 2.0 experimental recipe!")
                        st.rerun()
                except Exception as exc:
                    st.error(f"Rejected invalid recipe JSON: {exc}")

            st.divider()
            st.subheader("Full-Resolution Tiled Colour-Managed Export (256 rows/tile, Frozen G3.1)")
            fmt_g31 = st.selectbox("Output format", ["sRGB JPEG (q95, 4:4:4, ICC)", "16-bit sRGB TIFF (ICC reference)"], key="fmt_g31")
            if st.button("Render & Export Full Resolution (Frozen G3.1)", type="primary"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                stem = active_dng.stem if active_dng else "synthetic_chart"
                full_g31 = render_active_g31(g31_recipe, full_res=True)
                tag = g31_recipe.profile_id.split(".")[-1]
                if "JPEG" in fmt_g31:
                    out_img = export_jpeg(full_g31.srgb, OUTPUTS_DIR / f"{stem}-g31-{tag}-{ts}.jpg", quality=95, protected_source=active_dng)
                else:
                    out_img = export_tiff_16bit(full_g31.srgb, OUTPUTS_DIR / f"{stem}-g31-{tag}-{ts}.tif", protected_source=active_dng)
                out_diag = export_v2_render_diagnostics(
                    full_g31,
                    g31_recipe,
                    source_sha,
                    OUTPUTS_DIR / f"{stem}-g31-{tag}-{ts}.diagnostics.json",
                    sensor_clipping=decoded_v2.sensor_clipping_pct if decoded_v2 else None,
                )
                st.success(
                    f"Exported {full_g31.output_width}×{full_g31.output_height} ({g31_recipe.display_name}) "
                    f"in {full_g31.render_time_ms:.1f} ms → `{out_img.name}` + `{out_diag.name}`"
                )

            with st.expander("Current Frozen G3.1 Recipe & Provenance JSON"):
                st.code(g31_recipe.to_json(), language="json")
        elif is_v2_exp:
            v2_recipe.profile_name = st.text_input("V2 Profile Name", value=v2_recipe.profile_name)
            rc1, rc2 = st.columns(2)
            if rc1.button("Save V2 Recipe JSON to workspace/recipes/"):
                RECIPES_DIR.mkdir(parents=True, exist_ok=True)
                safe = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in v2_recipe.profile_name).strip("_") or "v2_recipe"
                out_r = RECIPES_DIR / f"{safe}.v2.json"
                v2_recipe.save(out_r)
                st.success(f"Saved {out_r}")
            up_v2 = rc2.file_uploader("Import V2 Recipe JSON", type=["json"], key="import_v2_json")
            if up_v2 is not None:
                try:
                    st.session_state.v2_recipe = EngineV2Recipe.from_json(up_v2.getvalue().decode("utf-8"))
                    st.success("Imported & validated PureRAW-engine-2.0-r1 recipe!")
                    st.rerun()
                except V2ValidationError as exc:
                    st.error(f"Rejected invalid V2 recipe: {exc}")

            st.divider()
            st.subheader("Full-Resolution Tiled Colour-Managed Export (256 rows/tile)")
            fmt_v2 = st.selectbox("Output format", ["sRGB JPEG (q95, 4:4:4, ICC)", "16-bit sRGB TIFF (ICC reference)"])
            if st.button("Render & Export Full Resolution (Engine 2.0)", type="primary"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                stem = active_dng.stem if active_dng else "synthetic_chart"
                full_v2 = render_active_v2(v2_recipe, full_res=True)
                if "JPEG" in fmt_v2:
                    out_img = export_jpeg(full_v2.srgb, OUTPUTS_DIR / f"{stem}-v2-{ts}.jpg", quality=95, protected_source=active_dng)
                else:
                    out_img = export_tiff_16bit(full_v2.srgb, OUTPUTS_DIR / f"{stem}-v2-{ts}.tif", protected_source=active_dng)
                out_diag = export_v2_render_diagnostics(
                    full_v2,
                    v2_recipe,
                    source_sha,
                    OUTPUTS_DIR / f"{stem}-v2-{ts}.diagnostics.json",
                    sensor_clipping=decoded_v2.sensor_clipping_pct if decoded_v2 else None,
                )
                st.success(
                    f"Exported {full_v2.output_width}×{full_v2.output_height} in {full_v2.render_time_ms:.1f} ms → "
                    f"`{out_img.name}` + `{out_diag.name}`"
                )

            with st.expander("Current PureRAW-engine-2.0-r1 Recipe JSON"):
                st.code(v2_recipe.to_json(), language="json")
        else:
            legacy_recipe.profile_name = st.text_input("Legacy Profile Name", value=legacy_recipe.profile_name)
            if st.button("Render & Export Full Resolution (Legacy V0.6)", type="primary"):
                OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
                ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                stem = active_dng.stem if active_dng else "synthetic_chart"
                full_leg = render_active_legacy(legacy_recipe, full_res=True)
                out_img = export_jpeg(full_leg.srgb, OUTPUTS_DIR / f"{stem}-v06-{ts}.jpg", quality=95, protected_source=active_dng)
                out_diag = export_render_diagnostics(full_leg, legacy_recipe, source_sha, OUTPUTS_DIR / f"{stem}-v06-{ts}.diagnostics.json")
                st.success(f"Exported Legacy V0.6 {full_leg.output_width}×{full_leg.output_height} → `{out_img.name}` + `{out_diag.name}`")
            with st.expander("Current Legacy V0.6 Recipe JSON"):
                st.code(legacy_recipe.to_json(), language="json")


if __name__ == "__main__":
    main()
