"""PureRAW Lab V0.6 — Local Desktop RAW Research Laboratory (Streamlit UI).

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

from pureraw_lab import ENGINE_VERSION, __version__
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
from pureraw_lab.contracts import STAGE_CONTRACTS
from pureraw_lab.decoder import DEMOSAIC_ALGORITHMS, libraw_version_string
from pureraw_lab.export import (
    export_jpeg,
    export_png,
    export_render_diagnostics,
    export_tiff_16bit,
    srgb_float_to_uint8,
)
from pureraw_lab.ingestion import HEIF_AVAILABLE, inspect_raw_file, load_reference_image
from pureraw_lab.pipeline import LabPipeline
from pureraw_lab.recipes import (
    HSL_BANDS,
    IDENTITY_MATRIX_3X3,
    LAB_PRESETS,
    LabRecipe,
    preset_neutral,
)
from pureraw_lab.tone import render_clipping_overlay, sample_curve_for_plot

LAB_ROOT = Path(__file__).resolve().parent
WORKSPACE = LAB_ROOT / "workspace"
ORIGINALS_DIR = WORKSPACE / "originals"
REF_JPEGS_DIR = WORKSPACE / "reference_jpegs"
OUTPUTS_DIR = WORKSPACE / "outputs"
CALIBRATION_DIR = WORKSPACE / "calibration"
RECIPES_DIR = WORKSPACE / "recipes"
NOTES_DIR = WORKSPACE / "notes"


def _make_synthetic_test_linear(height: int = 480, width: int = 720) -> np.ndarray:
    """Built-in synthetic linear sRGB test chart (color patches + smooth grayscale ramp + fine texture)."""
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    img = np.zeros((height, width, 3), dtype=np.float32)

    # Top half: smooth linear ramp (0.0 -> 1.35 to test highlight shoulder roll-off!)
    ramp_h = height // 3
    ramp_x = np.linspace(0.0, 1.35, width, dtype=np.float32)[None, :]
    img[:ramp_h, :, :] = ramp_x[:, :, None]

    # Middle third: 6x2 synthetic colour & skin-tone patches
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

    # Bottom third: fine high-frequency texture pattern + dark shadow gradient
    y_bot = y[mid_bot:, :]
    tex = 0.18 + 0.12 * np.sin(x * 160.0) * np.cos(y_bot * 90.0)
    shadow_fade = np.linspace(0.02, 0.65, width, dtype=np.float32)[None, :]
    bottom_val = np.clip(tex * shadow_fade, 0.002, 0.95)
    img[mid_bot:, :, 0] = bottom_val * 1.02
    img[mid_bot:, :, 1] = bottom_val * 1.00
    img[mid_bot:, :, 2] = bottom_val * 0.96
    return img


@st.cache_resource
def get_pipeline() -> LabPipeline:
    return LabPipeline(max_cached_decodes=3)


def _list_dng_files() -> list[Path]:
    ORIGINALS_DIR.mkdir(parents=True, exist_ok=True)
    return sorted([p for p in ORIGINALS_DIR.iterdir() if p.is_file() and p.suffix.lower() == ".dng"])


def _list_reference_images() -> list[Path]:
    REF_JPEGS_DIR.mkdir(parents=True, exist_ok=True)
    exts = {".jpg", ".jpeg", ".png", ".tif", ".tiff", ".heic", ".heif"}
    return sorted([p for p in REF_JPEGS_DIR.iterdir() if p.is_file() and p.suffix.lower() in exts])


def _init_session_state() -> None:
    if "recipe" not in st.session_state:
        st.session_state.recipe = preset_neutral()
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


def _plot_tone_curve(recipe: LabRecipe) -> plt.Figure:
    xs, ys = sample_curve_for_plot(recipe.tone, num_points=256)
    fig, ax = plt.subplots(figsize=(4.4, 3.6), facecolor="#121417")
    ax.set_facecolor("#121417")
    ax.plot([0, 1], [0, 1], "--", color="#444A54", linewidth=1.0, label="Identity")
    ax.plot(xs, ys, color="#E0B870", linewidth=2.2, label="Tone Curve")
    ax.axvline(recipe.tone.highlight_shoulder, color="#7A869A", linestyle=":", linewidth=1.0, label="Shoulder")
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


def main() -> None:
    st.set_page_config(
        page_title=f"PureRAW Lab v{__version__}",
        layout="wide",
        initial_sidebar_state="expanded",
    )
    _init_session_state()
    pipeline = get_pipeline()
    recipe: LabRecipe = st.session_state.recipe

    # --- Sidebar: Source Selection, Preset Loader, Preview Resolution ---
    with st.sidebar:
        st.title("PureRAW Lab")
        st.caption(f"v{__version__} · Engine `{ENGINE_VERSION}` · {libraw_version_string()}")
        st.caption("Localhost-only · Offline · Originals read-only")

        st.divider()
        st.subheader("1. RAW Source")
        uploaded_dng = st.file_uploader(
            "Import Bayer DNG (saved read-only to workspace/originals)",
            type=["dng"],
            help="Imported files are copied into lab/workspace/originals/ (gitignored) and never overwritten.",
        )
        if uploaded_dng is not None:
            ORIGINALS_DIR.mkdir(parents=True, exist_ok=True)
            dest = ORIGINALS_DIR / uploaded_dng.name
            if not dest.exists():
                dest.write_bytes(uploaded_dng.getvalue())
                st.success(f"Imported {uploaded_dng.name}")

        dng_files = _list_dng_files()
        source_choices = ["Synthetic Reference Test Chart (Built-in)"] + [p.name for p in dng_files]
        selected_label = st.selectbox("Active source", source_choices)
        active_dng: Path | None = None
        if selected_label != source_choices[0]:
            active_dng = ORIGINALS_DIR / selected_label

        preview_res = st.select_slider(
            "Interactive preview long edge (px)",
            options=[800, 1200, 1600, 2048],
            value=1200,
            help="Downsamples decoded linear RGB for fast interactive edits; export always renders full native resolution.",
        )

        st.divider()
        st.subheader("2. Laboratory Presets")
        preset_choice = st.selectbox("Load starting point", list(LAB_PRESETS.keys()))
        c1, c2 = st.columns(2)
        if c1.button("Load Preset", width="stretch"):
            st.session_state.recipe = LAB_PRESETS[preset_choice]()
            st.rerun()
        if c2.button("Reset Neutral", width="stretch"):
            st.session_state.recipe = preset_neutral()
            st.rerun()

        st.caption("Profiles are experimental laboratory starting points — not calibrated iPhone or OPPO profiles.")

    # --- Decode / Render Current Source ---
    inspection = None
    source_sha = None
    decoded_ref = None

    if active_dng is not None:
        try:
            inspection = inspect_raw_file(active_dng)
            source_sha = inspection.sha256
            decoded_ref = pipeline.get_decoded(active_dng, assumptions=recipe.decoder, half_size=False)
            render_res = pipeline.process_linear_array(
                decoded_ref.linear_rgb,
                recipe=recipe,
                decoder_info=decoded_ref.diagnostics_dict(),
                preview_max_edge=preview_res,
            )
        except Exception as exc:
            st.error(f"Could not decode {active_dng.name}: {exc}")
            return
    else:
        synth_linear = _make_synthetic_test_linear()
        render_res = pipeline.process_linear_array(
            synth_linear,
            recipe=recipe,
            decoder_info={"decoder_version": "synthetic-linear-chart (no DNG loaded)"},
            preview_max_edge=None,
        )

    tabs = st.tabs([
        "1. RAW Inspector",
        "2. Colour Lab",
        "3. Tone Lab",
        "4. Texture Lab",
        "5. Comparison",
        "6. Calibration",
        "7. Recipes & Export",
    ])

    # =========================================================================
    # TAB 1: RAW INSPECTOR
    # =========================================================================
    with tabs[0]:
        st.header("RAW Inspector")
        if inspection is None:
            st.info(
                "No DNG file loaded yet — showing built-in synthetic linear test chart. "
                "Upload a Bayer DNG from PureRAW iOS or Android Open Camera in the sidebar to inspect sensor metadata."
            )
            st.image(srgb_float_to_uint8(render_res.reference_srgb), caption="Built-in Synthetic Linear Reference Chart (sRGB display)", width="stretch")
        else:
            m1, m2, m3, m4 = st.columns(4)
            m1.metric("Camera", f"{inspection.make or ''} {inspection.model or 'Unknown'}".strip())
            m2.metric("RAW Mosaic", f"{inspection.raw_width} × {inspection.raw_height}")
            m3.metric("CFA / Container", f"{inspection.cfa_pattern} · {inspection.container_bit_depth or '?'}b")
            m4.metric("Exposure", f"ISO {inspection.iso or '—'} · {f'{inspection.exposure_seconds:.4g}s' if inspection.exposure_seconds else '—'}")

            st.caption(inspection.precision_note)
            if inspection.warnings:
                for w in inspection.warnings:
                    st.warning(w)

            col_l, col_r = st.columns([1.2, 1.0])
            with col_l:
                st.subheader("Reference Linear Decode (No Creative Edits)")
                st.image(
                    srgb_float_to_uint8(render_res.reference_srgb),
                    caption=f"LibRaw Reference ({recipe.decoder.demosaic_algorithm}, no_auto_bright=True, linear->sRGB)",
                    width="stretch",
                )
                st.caption(
                    f"Decoder clipping: {render_res.decoder_info.get('decoder_clipped_pixels_pct', 0):.3f}% · "
                    f"Decode time: {render_res.decoder_info.get('decode_duration_ms', 0):.1f} ms"
                )
            with col_r:
                st.subheader("Sensor & DNG Metadata")
                st.json({
                    "file_name": inspection.file_name,
                    "sha256": inspection.sha256,
                    "lens_model": inspection.lens_model,
                    "dng_version": inspection.dng_version,
                    "orientation": inspection.orientation,
                    "black_levels_per_channel": inspection.black_levels_per_channel,
                    "white_level": inspection.white_level,
                    "raw_min_max_counts": inspection.raw_min_max_counts,
                    "raw_clipping_per_channel_pct": inspection.raw_clipping_per_channel_pct,
                    "camera_wb_multipliers": inspection.camera_wb_multipliers,
                    "as_shot_neutral": inspection.as_shot_neutral,
                    "color_matrix_1": inspection.color_matrix_1,
                    "color_matrix_2": inspection.color_matrix_2,
                })
                if inspection.sidecar_json:
                    with st.expander("Companion PureRAW JSON Sidecar"):
                        st.json(inspection.sidecar_json)

            with st.expander("Pipeline Stage Contracts (C++ / Metal / Vulkan Portability)"):
                st.json([c.to_dict() for c in STAGE_CONTRACTS])

    # =========================================================================
    # TAB 2: COLOUR LABORATORY
    # =========================================================================
    with tabs[1]:
        st.header("Colour Laboratory")
        col_ctrl, col_img = st.columns([1.0, 1.3])
        with col_ctrl:
            recipe.exposure.exposure_ev = st.slider("Exposure (EV)", -3.0, 3.0, float(recipe.exposure.exposure_ev), 0.05)
            recipe.color.monochrome = st.checkbox("Monochrome luminance conversion", value=recipe.color.monochrome)

            c_t, c_m = st.columns(2)
            recipe.color.temperature_shift = c_t.slider("Temp shift", -1.0, 1.0, float(recipe.color.temperature_shift), 0.02, help="Relative linear WB warm/cool shift after decoder WB.")
            recipe.color.tint_shift = c_m.slider("Tint shift", -1.0, 1.0, float(recipe.color.tint_shift), 0.02, help="Relative green/magenta shift in linear RGB.")

            st.markdown("**RGB Channel Gains**")
            g1, g2, g3 = st.columns(3)
            recipe.color.rgb_gains[0] = g1.number_input("R gain", 0.25, 4.0, float(recipe.color.rgb_gains[0]), 0.02)
            recipe.color.rgb_gains[1] = g2.number_input("G gain", 0.25, 4.0, float(recipe.color.rgb_gains[1]), 0.02)
            recipe.color.rgb_gains[2] = g3.number_input("B gain", 0.25, 4.0, float(recipe.color.rgb_gains[2]), 0.02)

            if not recipe.color.monochrome:
                recipe.color.saturation = st.slider("Saturation", -1.0, 1.0, float(recipe.color.saturation), 0.02)
                recipe.color.vibrance = st.slider("Vibrance (luma/sat aware)", -1.0, 1.0, float(recipe.color.vibrance), 0.02)

            with st.expander("Creative 3×3 Colour Matrix (Row-Major: RGB_out = RGB_in @ M.T)"):
                st.caption("Applied in linear sRGB AFTER sensor calibration. Keep row sums near 1.0 to preserve neutral grays.")
                for r_i, r_lbl in enumerate(["R out", "G out", "B out"]):
                    cols = st.columns(3)
                    for c_i, c_lbl in enumerate(["R", "G", "B"]):
                        recipe.color.creative_matrix[r_i][c_i] = cols[c_i].number_input(
                            f"{r_lbl}←{c_lbl}", -1.5, 2.5, float(recipe.color.creative_matrix[r_i][c_i]), 0.01,
                            key=f"mat_{r_i}_{c_i}",
                        )
                if st.button("Reset Matrix to Identity"):
                    recipe.color.creative_matrix = copy.deepcopy(IDENTITY_MATRIX_3X3)
                    st.rerun()

            if not recipe.color.monochrome:
                with st.expander("Selective 6-Band HSL"):
                    band_name = st.selectbox("Band", list(HSL_BANDS))
                    b = recipe.color.selective_hsl[band_name]
                    b.hue_shift_deg = st.slider(f"{band_name.title()} Hue (°)", -30.0, 30.0, float(b.hue_shift_deg), 1.0)
                    b.saturation = st.slider(f"{band_name.title()} Saturation", -1.0, 1.0, float(b.saturation), 0.05)
                    b.luminance = st.slider(f"{band_name.title()} Luminance", -0.5, 0.5, float(b.luminance), 0.02)

        with col_img:
            updated_res = pipeline.process_linear_array(
                decoded_ref.linear_rgb if decoded_ref else _make_synthetic_test_linear(),
                recipe=recipe,
                decoder_info=render_res.decoder_info,
                preview_max_edge=preview_res if decoded_ref else None,
            )
            st.image(srgb_float_to_uint8(updated_res.srgb), caption=f"Experimental Render ({updated_res.total_duration_ms:.1f} ms)", width="stretch")
            st.pyplot(_plot_histograms(updated_res.srgb), clear_figure=True)

    # =========================================================================
    # TAB 3: TONE LABORATORY
    # =========================================================================
    with tabs[2]:
        st.header("Tone Laboratory")
        tc_l, tc_r = st.columns([1.0, 1.3])
        with tc_l:
            recipe.tone.black_point = st.slider("Black point", 0.0, 0.15, float(recipe.tone.black_point), 0.005)
            recipe.tone.white_point = st.slider("White point", 0.85, 1.0, float(recipe.tone.white_point), 0.005)
            recipe.tone.shadows = st.slider("Shadows (lift / depth)", -0.5, 0.5, float(recipe.tone.shadows), 0.02)
            recipe.tone.midtone_contrast = st.slider("Midtone contrast", -0.5, 0.5, float(recipe.tone.midtone_contrast), 0.02)
            recipe.tone.highlight_compression = st.slider("Highlight compression", 0.0, 1.0, float(recipe.tone.highlight_compression), 0.02)
            recipe.tone.highlight_shoulder = st.slider("Highlight shoulder knee", 0.55, 0.95, float(recipe.tone.highlight_shoulder), 0.02)
            recipe.tone.s_curve_strength = st.slider("Photographic S-curve", 0.0, 0.5, float(recipe.tone.s_curve_strength), 0.02)
            show_clip = st.checkbox("Overlay highlight (red) & shadow (blue) clipping", value=False)
            st.pyplot(_plot_tone_curve(recipe), clear_figure=True)

        with tc_r:
            tone_res = pipeline.process_linear_array(
                decoded_ref.linear_rgb if decoded_ref else _make_synthetic_test_linear(),
                recipe=recipe,
                decoder_info=render_res.decoder_info,
                preview_max_edge=preview_res if decoded_ref else None,
            )
            display_arr = render_clipping_overlay(tone_res.srgb) if show_clip else tone_res.srgb
            st.image(srgb_float_to_uint8(display_arr), caption=f"Tone Render ({tone_res.total_duration_ms:.1f} ms)", width="stretch")
            c1, c2 = st.columns(2)
            c1.metric("Highlight Clipped (≥ 99.6%)", f"{tone_res.clipping.highlight_clipped_pct:.3f}%")
            c2.metric("Shadow Clipped (≤ 0.4%)", f"{tone_res.clipping.shadow_clipped_pct:.3f}%")

    # =========================================================================
    # TAB 4: TEXTURE LABORATORY
    # =========================================================================
    with tabs[3]:
        st.header("Texture Laboratory")
        st.caption("Different LibRaw demosaicing algorithms (AHD, DCB, DHT, PPG, VNG, LINEAR) exhibit distinct edge sharpness, zipper artifacts, false colour, and noise texture.")
        tx_l, tx_r = st.columns([1.0, 1.4])
        with tx_l:
            algos = list(DEMOSAIC_ALGORITHMS.keys())
            cur_idx = algos.index(recipe.decoder.demosaic_algorithm) if recipe.decoder.demosaic_algorithm in algos else 0
            recipe.decoder.demosaic_algorithm = st.selectbox("LibRaw Demosaic Algorithm", algos, index=cur_idx)
            recipe.detail.sharpening_amount = st.slider("Minimal luminance sharpening", 0.0, 1.0, float(recipe.detail.sharpening_amount), 0.02)
            recipe.detail.sharpening_radius = st.slider("Sharpening radius (px)", 0.5, 2.5, float(recipe.detail.sharpening_radius), 0.1)
            recipe.detail.luminance_nr = st.slider("Luminance NR (bilateral)", 0.0, 1.0, float(recipe.detail.luminance_nr), 0.02)
            recipe.detail.chroma_nr = st.slider("Chroma NR (Cb/Cr only)", 0.0, 1.0, float(recipe.detail.chroma_nr), 0.02)
            recipe.detail.grain_amount = st.slider("Deterministic grain", 0.0, 1.0, float(recipe.detail.grain_amount), 0.02)
            recipe.detail.grain_seed = int(st.number_input("Grain seed", 0, 999999, int(recipe.detail.grain_seed), 1))

            st.markdown("**Synchronized 100% Crop Center**")
            crop_x = st.slider("Crop X", 0.0, 1.0, 0.5, 0.02)
            crop_y = st.slider("Crop Y", 0.0, 1.0, 0.5, 0.02)
            crop_sz = st.select_slider("Crop size (native px)", options=[256, 384, 512], value=384)

        with tx_r:
            full_linear = (
                pipeline.get_decoded(active_dng, assumptions=recipe.decoder, half_size=False).linear_rgb
                if active_dng is not None
                else _make_synthetic_test_linear()
            )
            crop_lin, box = extract_100_percent_crop(full_linear, crop_x, crop_y, crop_size=crop_sz)
            crop_res = pipeline.process_linear_array(crop_lin, recipe=recipe, preview_max_edge=None)
            cc1, cc2 = st.columns(2)
            cc1.image(srgb_float_to_uint8(crop_res.reference_srgb), caption=f"Reference 100% Crop {box}", width="stretch")
            cc2.image(srgb_float_to_uint8(crop_res.srgb), caption=f"Experimental 100% Crop ({recipe.decoder.demosaic_algorithm})", width="stretch")

    # =========================================================================
    # TAB 5: COMPARISON & EVALUATION WORKSPACE
    # =========================================================================
    with tabs[4]:
        st.header("Comparison & Evaluation Workspace")
        cmp_mode = st.radio(
            "Comparison Mode",
            ["Reference vs Experimental", "Blind Randomized A/B", "External Reference JPEG/HEIC"],
            horizontal=True,
        )

        cur_res = pipeline.process_linear_array(
            decoded_ref.linear_rgb if decoded_ref else _make_synthetic_test_linear(),
            recipe=recipe,
            decoder_info=render_res.decoder_info,
            preview_max_edge=preview_res if decoded_ref else None,
        )

        if cmp_mode == "Reference vs Experimental":
            c_left, c_right = st.columns(2)
            c_left.image(srgb_float_to_uint8(cur_res.reference_srgb), caption="Reference Linear→sRGB", width="stretch")
            c_right.image(srgb_float_to_uint8(cur_res.srgb), caption=f"Experimental ({recipe.profile_name})", width="stretch")
            align = compare_aligned_images(cur_res.reference_srgb, cur_res.srgb)
            st.caption(
                f"Aligned diff — MAE: {align.mae} · RMSE: {align.rmse} · Max |Δ|: {align.max_abs_diff} · "
                f"Render: {cur_res.total_duration_ms:.1f} ms"
            )
        elif cmp_mode == "Blind Randomized A/B":
            assignment = create_blind_ab_assignment(st.session_state.blind_seed)
            img_a = cur_res.reference_srgb if assignment["A"] == "reference" else cur_res.srgb
            img_b = cur_res.reference_srgb if assignment["B"] == "reference" else cur_res.srgb
            ba, bb = st.columns(2)
            ba.image(srgb_float_to_uint8(img_a), caption="Candidate A", width="stretch")
            bb.image(srgb_float_to_uint8(img_b), caption="Candidate B", width="stretch")
            pref = st.radio("Human aesthetic preference", ["A", "B", "Tie"], horizontal=True)
            note_txt = st.text_input("Observation notes (saved to workspace/notes/)")
            b1, b2, b3 = st.columns(3)
            if b1.button("Record Preference"):
                saved = save_preference_note(
                    NOTES_DIR,
                    selected_label,
                    source_sha,
                    assignment,
                    pref,
                    recipe.profile_name,
                    note_txt,
                )
                st.session_state.blind_revealed = True
                st.success(f"Saved note to {saved.name}")
            if b2.button("Reveal Identities"):
                st.session_state.blind_revealed = True
            if b3.button("Re-randomize"):
                st.session_state.blind_seed += 1
                st.session_state.blind_revealed = False
                st.rerun()
            if st.session_state.blind_revealed:
                st.info(f"Candidate A = **{assignment['A']}** · Candidate B = **{assignment['B']}**")
        else:
            st.caption(f"Optional external JPEG/PNG/TIFF{'/HEIC' if HEIF_AVAILABLE else ''} reference comparison.")
            up_ref = st.file_uploader("Upload reference JPEG / HEIC", type=["jpg", "jpeg", "png", "heic", "heif"])
            if up_ref is not None:
                REF_JPEGS_DIR.mkdir(parents=True, exist_ok=True)
                ref_path = REF_JPEGS_DIR / up_ref.name
                ref_path.write_bytes(up_ref.getvalue())
            refs = _list_reference_images()
            if refs:
                ref_pick = st.selectbox("Reference image", [p.name for p in refs])
                ref_arr, ref_meta = load_reference_image(REF_JPEGS_DIR / ref_pick)
                e1, e2 = st.columns(2)
                e1.image(srgb_float_to_uint8(ref_arr), caption=f"Imported Reference ({ref_meta['width']}×{ref_meta['height']})", width="stretch")
                e2.image(srgb_float_to_uint8(cur_res.srgb), caption=f"PureRAW Lab ({cur_res.output_width}×{cur_res.output_height})", width="stretch")
                align = compare_aligned_images(ref_arr, cur_res.srgb)
                if not align.comparable:
                    for w in align.warnings:
                        st.warning(w)
                else:
                    st.caption(f"MAE: {align.mae} · RMSE: {align.rmse}")
            else:
                st.info("Upload an iPhone or PureRAW reference JPEG above to compare side by side.")

        with st.expander("Pixel Sampler & ROI Mean / Std"):
            h, w = cur_res.srgb.shape[:2]
            px = st.slider("Sample X", 0, max(0, w - 1), w // 2)
            py = st.slider("Sample Y", 0, max(0, h - 1), h // 2)
            roi_r = st.slider("ROI half-size (px)", 4, 64, 16)
            p_info = sample_pixel(cur_res.srgb, px, py)
            r_stats = compute_roi_stats(cur_res.srgb, px - roi_r, py - roi_r, px + roi_r, py + roi_r)
            st.json({"pixel": p_info, "roi": r_stats.to_dict()})

    # =========================================================================
    # TAB 6: SCIENTIFIC CALIBRATION FOUNDATION
    # =========================================================================
    with tabs[5]:
        st.header("Scientific Calibration Foundation")
        st.caption(
            "Reference illuminant: D65 (CIE 1931 2°) · Working space: Linear sRGB · Metric: CIEDE2000 (colour-science). "
            "Requires known measured reference chart values — never fabricates calibrated camera profiles."
        )
        chart_json = st.file_uploader("Import known reference colour-chart JSON", type=["json"])
        g1, g2, g3, g4 = st.columns(4)
        gx0 = g1.slider("Chart X0", 0.0, 0.9, 0.1, 0.02)
        gy0 = g2.slider("Chart Y0", 0.0, 0.9, 0.33, 0.02)
        gx1 = g3.slider("Chart X1", 0.1, 1.0, 0.9, 0.02)
        gy1 = g4.slider("Chart Y1", 0.1, 1.0, 0.66, 0.02)
        r_cnt = st.number_input("Chart rows", 1, 8, 4)
        c_cnt = st.number_input("Chart cols", 1, 12, 6)

        if chart_json is not None:
            CALIBRATION_DIR.mkdir(parents=True, exist_ok=True)
            chart_path = CALIBRATION_DIR / chart_json.name
            chart_path.write_bytes(chart_json.getvalue())
            try:
                specs = load_reference_chart_json(chart_path)
                src_lin = decoded_ref.linear_rgb if decoded_ref is not None else _make_synthetic_test_linear()
                sampled = sample_grid_patches(src_lin, (gx0, gy0, gx1, gy1), rows=int(r_cnt), cols=int(c_cnt))
                cal_report = run_calibration_evaluation(
                    sampled,
                    specs,
                    camera_model=inspection.model if inspection else "Synthetic",
                    source_sha256=source_sha,
                )
                m1, m2, m3, m4 = st.columns(4)
                m1.metric("Mean ΔE2000 Before", f"{cal_report.mean_delta_e2000_before:.2f}")
                m2.metric("Mean ΔE2000 After", f"{cal_report.mean_delta_e2000_after:.2f}")
                m3.metric("Max ΔE2000 Before", f"{cal_report.max_delta_e2000_before:.2f}")
                m4.metric("Max ΔE2000 After", f"{cal_report.max_delta_e2000_after:.2f}")
                st.json({
                    "wb_neutral_gains": cal_report.wb_neutral_gains,
                    "fitted_matrix_3x3": cal_report.fitted_matrix_3x3,
                })
                if st.button("Export Calibration Report JSON"):
                    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                    out_cal = CALIBRATION_DIR / f"calibration-{ts}.json"
                    out_cal.write_text(cal_report.to_json(), encoding="utf-8")
                    st.success(f"Saved {out_cal}")
            except Exception as exc:
                st.error(f"Calibration evaluation error: {exc}")
        else:
            st.info(
                "Upload a measured reference chart JSON (`{\"illuminant\": \"D65\", \"patches\": [{\"name\": ..., \"srgb\": [r,g,b], \"is_neutral\": bool}]}`) "
                "to evaluate white balance, fit a 3×3 CCM, and measure CIEDE2000 patch errors."
            )

    # =========================================================================
    # TAB 7: RECIPES & FULL-RESOLUTION EXPORT
    # =========================================================================
    with tabs[6]:
        st.header("Portable Recipes & Full-Resolution Export")
        recipe.profile_name = st.text_input("Profile / recipe name", value=recipe.profile_name)
        recipe.description = st.text_area("Description", value=recipe.description, height=70)

        rc1, rc2, rc3 = st.columns(3)
        if rc1.button("Save Recipe JSON to workspace/recipes/"):
            RECIPES_DIR.mkdir(parents=True, exist_ok=True)
            safe = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in recipe.profile_name).strip("_") or "recipe"
            out_r = RECIPES_DIR / f"{safe}.json"
            recipe.save(out_r)
            st.success(f"Saved {out_r}")
        if rc2.button("Duplicate Recipe"):
            st.session_state.recipe = recipe.duplicate(f"{recipe.profile_name} Copy")
            st.rerun()
        up_recipe = rc3.file_uploader("Import Recipe JSON", type=["json"])
        if up_recipe is not None:
            try:
                st.session_state.recipe = LabRecipe.from_json(up_recipe.getvalue().decode("utf-8"))
                st.success("Imported recipe!")
                st.rerun()
            except Exception as exc:
                st.error(f"Invalid recipe JSON: {exc}")

        st.divider()
        st.subheader("Full-Resolution Colour-Managed Export")
        export_fmt = st.selectbox("Output format", ["sRGB JPEG (quality 95)", "16-bit sRGB TIFF", "sRGB PNG"])
        jpeg_q = st.slider("JPEG quality", 80, 100, 95) if "JPEG" in export_fmt else 95

        if st.button("Render & Export Full Resolution", type="primary"):
            OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
            ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            stem = active_dng.stem if active_dng else "synthetic_chart"
            full_res = (
                pipeline.render_dng(active_dng, recipe=recipe, preview_max_edge=None)
                if active_dng is not None
                else pipeline.process_linear_array(_make_synthetic_test_linear(), recipe=recipe, preview_max_edge=None)
            )
            if "JPEG" in export_fmt:
                out_img = export_jpeg(full_res.srgb, OUTPUTS_DIR / f"{stem}-{ts}.jpg", quality=jpeg_q, protected_source=active_dng)
            elif "TIFF" in export_fmt:
                out_img = export_tiff_16bit(full_res.srgb, OUTPUTS_DIR / f"{stem}-{ts}.tif", protected_source=active_dng)
            else:
                out_img = export_png(full_res.srgb, OUTPUTS_DIR / f"{stem}-{ts}.png", protected_source=active_dng)
            out_diag = export_render_diagnostics(full_res, recipe, source_sha, OUTPUTS_DIR / f"{stem}-{ts}.diagnostics.json")
            st.success(
                f"Exported {full_res.output_width}×{full_res.output_height} in {full_res.total_duration_ms:.1f} ms → "
                f"`{out_img.name}` + `{out_diag.name}`"
            )

        with st.expander("Current Portable Recipe JSON (schema v1)"):
            st.code(recipe.to_json(), language="json")
        with st.expander("Advisory Swift ProcessingRecipe Correspondence (Read-Only)"):
            st.json(recipe.to_swift_compatible_summary())


if __name__ == "__main__":
    main()
