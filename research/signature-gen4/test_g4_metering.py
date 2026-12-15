"""V0.7.3 linear shoulder invariants, independent of the creative LUTs."""
import numpy as np
from g4_oracle import compress_highlights, g


def test_shadow_and_midtone_identity():
    rgb = np.random.default_rng(15).uniform(0, .65, (128, 100, 3)).astype("f")
    np.testing.assert_array_equal(compress_highlights(rgb), rgb)


def test_neutral_ramp_and_join():
    values = np.linspace(0, 3, 3001, dtype="f")
    rgb = np.repeat(values[:, None], 3, axis=1)
    result = compress_highlights(rgb)
    assert np.all(np.diff(result[:, 0]) > 0)
    np.testing.assert_allclose(result[650], .65, atol=1e-7)
    np.testing.assert_allclose(result[651] - result[650], .001, atol=2e-7)
    assert .995 < result[-1, 0] < 1
    assert np.all(result[651:] <= rgb[651:])


def test_color_ratios_and_positive_ev_extremes():
    rgb = np.array([[1, .2, .05], [.8, 1, .3], [3, 2, 1], [.1, .2, 24]], dtype="f")
    result = compress_highlights(rgb)
    np.testing.assert_array_equal(result[0], rgb[0])
    np.testing.assert_allclose(result / result[:, :1], rgb / rgb[:, :1], rtol=2e-6)
    assert np.max(result) <= g.DOMAIN
    assert np.all(result @ g.Y <= 1)
