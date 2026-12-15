"""Synthetic checks for the second Lab candidate, independent of device evidence."""
import numpy as np
import pytest
import authentic_v2 as v
import signature_g4 as g

OLD = g.LOOKS["G4_Authentic"]


def test_tone_guards():
    y = np.geomspace(.00001, 16, 4096)
    t = g.tone(y,v.LOOK)
    assert np.all(np.diff(t)>0)
    assert np.all(t[y<.05]<y[y<.05])
    mid = (y>=.18)&(y<=.50)
    assert np.all(t[mid]>g.tone(y[mid],OLD))
    assert 1.18 <= v.LOOK.toe <= 1.22
    assert t[-1]<1


def test_shadow_fade():
    y = np.array([0,.015,.03,.059,.06,.08])
    plain, protected = v.fade(y,0), v.fade(y,1)
    np.testing.assert_allclose(plain[0],.68)
    assert (protected[:4]>plain[:4]).all()
    assert np.all(np.diff(plain)>=0)
    np.testing.assert_array_equal(plain[4:],1)


def test_lut_range_and_repeatability():
    table = v.cube()
    np.testing.assert_array_equal(v.cube(),table)
    np.testing.assert_array_equal(table[0,0,0],0)
    assert table.shape == (33,33,33,3) and table.min()>=0
    assert np.rint(g.v2.srgb_encode_v2(table)*255).max()<255
    grid = np.geomspace(.0005, 3, 800, dtype="f")
    neutral = np.repeat(grid[:,None],3,axis=-1)
    rgb = v.lookup(neutral,table)
    assert (np.diff(rgb @ g.v2.Y_WEIGHTS_32)>0).all()
    assert np.max(np.abs(rgb-v.point(neutral)))<.005


def test_step_and_texture():
    step = np.full((96,144,3),.02,dtype="f")
    step[:,72:] = .42
    np.testing.assert_allclose(v.adjusted(step,g.detail(step,100)),step,atol=1e-6)
    w = np.sin(np.arange(144,dtype="f")*np.pi/6)
    tile = np.broadcast_to(.28+.015*w[None,:,None],step.shape).copy()
    bands = g.detail(tile,100)
    assert v.adjusted(tile,bands).std() > g.adjusted(tile,bands,OLD).std()
    np.testing.assert_array_equal(v.adjusted(tile,bands),v.adjusted(tile,bands))


@pytest.mark.parametrize("h,c,target",[(44,.06,37),(24,.16,37),(118,.13,137),(235,.1,251)])
def test_material_hue_order(h,c,target):
    angle = np.radians(h)
    lab = np.array([[.60,c*np.cos(angle),c*np.sin(angle)]],dtype="f")
    rgb = (lab @ g.INV_LAB.T)**3 @ g.INV_LMS.T
    rec = rgb @ np.linalg.inv(g.v2.REC_TO_SRGB_32).T
    assert rec.min()>0
    for result in (v.point(rec),v.lookup(rec,v.cube())):
        _,a,b = g.v2.oklab_v2(result)[0]
        hue = np.degrees(np.arctan2(b,a)) % 360
        assert abs(hue-target)<abs(h-target)
        assert .7*c < np.hypot(a,b) < 1.5*c
        if h==44:
            assert abs(hue-h)<3
