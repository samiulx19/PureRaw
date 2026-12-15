"""Release locks. These tests require no private photographs."""
import hashlib
import json
import numpy as np
import pytest
from freeze_g4 import ASSETS, PROFILES, ROOT, shoulder, v, g
from g4_oracle import samples


@pytest.mark.parametrize("name", PROFILES)
def test_assets(name):
    hashes=json.loads((ROOT/"research/signature-gen4/frozen.json").read_text())
    data=(ASSETS/(name+".g4lut")).read_bytes()
    assert len(data)==33**3*3*4
    assert hashlib.sha256(data).hexdigest()==hashes[name]
    assert hashes[name] in (ROOT/"Core/G4Metal.swift").read_text()
    expected=shoulder() if name=="Authentic" else g.cube(PROFILES[name])
    assert data==expected.astype("<f4").tobytes()
    ys,xs=samples()
    assert (ASSETS/(name+".g4ref")).stat().st_size == ys.size*xs.size*15


def test_v21_preserves_low_cells_and_neutral_order():
    lut=shoulder()
    old=v.cube()
    q=np.expm1(np.linspace(0,np.log1p(g.SHAPE*g.DOMAIN),33,dtype="f"))/g.SHAPE
    grid=np.stack(np.meshgrid(q,q,q,indexing="ij"),-1)
    # Every vertex on every potentially reachable cell under +0.09 stop.
    low=grid[:-1,:-1,:-1]@g.Y <= .35*2**.09
    for i,j,k in np.ndindex(2,2,2):
        s=np.s_[i:i+32,j:j+32,k:k+32]
        np.testing.assert_array_equal(old[s][low],lut[s][low])
    n=np.repeat(np.geomspace(.0001,4,12000,dtype="f")[:,None],3,axis=1)
    t=v.lookup(n,lut)
    assert np.all(np.diff(t@g.v2.Y_WEIGHTS_32)>0)
    assert np.all(lut<=old)
    assert np.max(old-lut)>0
