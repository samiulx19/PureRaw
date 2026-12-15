"""Synthetic controls. No private captures needed."""
import numpy as np
import pytest
import signature_g4 as g
from prepare import verify_frozen_manifest


def test_frozen_artifacts():
    assert len(verify_frozen_manifest()) == 8


@pytest.mark.parametrize("p", g.LOOKS.values())
def test_tone_and_range(p):
    x = np.geomspace(.00001, 64, 4096)
    y = g.tone(x, p)
    assert (np.diff(y) > 0).all()
    assert y[-1] < 1 and y[0] < x[0]
    center = g.tone(np.array([.179999, .18, .180001]), p)
    np.testing.assert_allclose(center[1], p.gray)
    np.testing.assert_allclose(np.diff(center)*.18e6/p.gray, p.slope, rtol=.0001)
    grid = g.cube(p)
    assert grid.shape == (33, 33, 33, 3)
    assert np.isfinite(grid).all() and np.min(grid) >= 0 and np.max(grid) <= .993
    assert np.rint(255*g.v2.srgb_encode_v2(grid)).max() < 255
    np.testing.assert_array_equal(grid[0, 0, 0], [0, 0, 0])


@pytest.mark.parametrize("p", g.LOOKS.values())
def test_step_and_determinism(p):
    scene = np.full((80, 140, 3), .015, dtype="f")
    scene[:, 70:] = .65
    bands = g.detail(scene, 100)
    enhanced = g.adjusted(scene, bands, p)
    np.testing.assert_allclose(enhanced, scene, atol=1e-6)
    a = g.render(scene, bands, p)
    np.testing.assert_array_equal(a, g.render(scene, g.detail(scene, 100), p))
    with pytest.raises(ValueError):
        g.lookup(scene*10, g.cube(p))


@pytest.mark.parametrize("p", g.LOOKS.values())
def test_chroma_and_skin(p):
    # Equal lightness with different relative chroma for skin, leaf and terracotta.
    h = np.radians([52, 126, 26])
    c = np.array([.070, .115, .143])
    lab = np.stack([np.full(3,.60), c*np.cos(h), c*np.sin(h)], axis=-1).astype("f")
    rgb = (lab @ g.INV_LAB.T)**3 @ g.INV_LMS.T
    rec = rgb @ np.linalg.inv(g.v2.REC_TO_SRGB_32).T
    assert rec.min() > 0
    result = g.v2.oklab_v2(g.point(rec, p))
    turns = np.degrees(np.arctan2(result[:,2], result[:,1])) - np.degrees(h)
    assert abs(turns[0]) < 1 and turns[1] > 4 and turns[2] < -1
    ramp = np.array([.005, .025, .055, .1], dtype="f")
    leaf = rec[1] * (ramp/(rec[1] @ g.Y))[:,None]
    out = g.v2.oklab_v2(g.point(leaf,p))
    assert (np.diff(np.hypot(out[:,1], out[:,2])/out[:,0]) > 0).all()
