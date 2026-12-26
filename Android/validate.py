"""Run using the Android virtual environment. Private results stay in out/."""
from pathlib import Path
import csv, json, subprocess, sys, struct
import numpy as np
import rawpy, tifffile
from PIL import Image, ImageDraw

base = Path(__file__).resolve().parent
out = base / 'out'
out.mkdir(exist_ok=True)
exe = out / 'neutral.exe'

def run(*args, fail=False):
    p = subprocess.run([exe, *args], capture_output=True, text=True)
    if fail:
        assert p.returncode != 0 and p.stderr.strip(), p.stdout
        return p.stderr.strip()
    if p.returncode:
        raise RuntimeError(p.stderr)
    return json.loads(p.stdout)

def fixture(path, level, ev=0, private=False, pattern=(0,1,1,2), photo=32803, android=False):
    # Unequal channel sensitivities and site black. DeltaH/V vary across active area.
    y,x = np.indices((66,82))
    site = (y%2)*2+x%2
    black = np.array([64,72,66,75])[site]+x+y
    neutral = np.array([.5,1,.25])[np.array(pattern)[site]]
    a = np.rint(black+(4000-black)*level*neutral).astype('uint16')
    mat = np.array([.4124564,.3575761,.1804375,.2126729,.7151522,.072175,
                    .0193339,.119192,.9503041]).reshape(3,3)
    cm = np.diag([.5,1,.25]) @ np.linalg.inv(mat)
    rat = lambda arr: tuple(k for v in arr for k in (round(v*1000000),1000000))
    tags = [(50706,'B',4,(1,4,0,0)),(33421,'H',2,(2,2)),(33422,'B',4,pattern),
            (50713,'H',2,(2,2)),(50714,'H',4,(64,72,66,75)),(50717,'H',1,4000),
            (50715,'2i',82,rat(range(82))),(50716,'2i',66,rat(range(66))),
            (50719,'I',2,(1,1)),(50720,'I',2,(80,64)),(274,'H',1,6),
            (50721,'2i',9,rat(cm.flat)),(50728,'2I',3,rat([.5,1,.25])),
            (50730,'2i',1,(ev,1)),(50712,'H',4096,tuple(range(4096)))]
    if android:
        # Independent known D50 forward matrix, per-site gains and non-identity linearization.
        fm=np.array([[.4360747,.3850649,.1430804],[.2225045,.7168786,.0606169],
                     [.0139322,.0971045,.7141733]])
        payload=struct.pack('>I',5)
        for j in range(4):
            data=struct.pack('>10I4dI4f',j//2,j%2,66,82,0,1,2,2,2,2,1,1,0,0,1,2,2,2,2)
            payload+=struct.pack('>4I',9,0x01030000,0,len(data))+data
        payload+=struct.pack('>9I',5,0x01030000,0,20,0,1,0,30,40)
        a[30,40]=4000
        tags=tags[:-1]+[(50712,'H',4096,tuple(range(1,4097))),
              (50964,'2i',9,rat(fm.flat)),(50723,'2i',9,rat(np.eye(3).flat)),
              (51009,'B',len(payload),payload)]
        a-=1
    if private:
        tags.append((37500,'B',4,b'test'))
    tifffile.imwrite(path,a,photometric=photo,metadata=None,extratags=[(*t,False) for t in tags])

def tests():
    src, jpg = out/'synthetic.dng',out/'synthetic.jpg'
    for pattern in [(0,1,1,2),(2,1,1,0),(1,0,2,1),(1,2,0,1)]:
        for level,ev in [(0,0),(.18,0),(.09,1),(.36,-1),(.5,0),(1,0)]:
            fixture(src,level,ev,pattern=pattern)
            m=run(src,jpg)
            y=level*2**ev
            assert abs(m['linearMeanY']-y)<.0006, m
            assert (m['width'],m['height'])==(64,80)
            target=y if y<=.5 else 1-.25/y
            expected=255*(12.92*target if target<.0031308 else 1.055*target**(1/2.4)-.055)
            with Image.open(jpg) as im:
                assert np.abs(np.asarray(im).astype(float)-expected).max()<3
                assert not im.getexif()
            if level==1: assert sum(m['sensorClipBySite'])==66*82//2
    run(src,'--verify')
    fixture(src,.09,android=True)
    m=run(src,jpg)
    assert m['forward'] and m['gainMaps']==4 and m['badPixels']==1 and abs(m['linearMeanY']-.18)<.0006,m
    assert np.abs(np.asarray(Image.open(jpg)).astype(float)-118).max()<3
    run(src,'--verify')
    fixture(src,.18,private=True)
    assert 'Unsafe' in run(src,'--verify',fail=True)
    fixture(src,.18,photo=1)
    run(src,jpg,fail=True)
    src.write_bytes(src.read_bytes()[:200])
    run(src,jpg,fail=True)
    print('24 neutral/exposure/CFA cases and privacy, truncation and non-CFA checks passed',flush=True)

def thumbnail(im):
    im.thumbnail((240,300))
    return im

def evaluate(src,i,sheet):
    jpg=out/(src.stem+'.jpg')
    dump=out/'codes.bin'
    m=run(src,jpg,dump)
    with rawpy.imread(str(src)) as raw:
        codes=np.fromfile(dump,'<u2').reshape(raw.raw_image.shape)
        assert np.array_equal(codes,raw.raw_image),src
        assert sum(m['sensorClipBySite'])==int((codes>=raw.white_level).sum())
        m['sensorMedian']=float(np.median(codes))
        m['black']=raw.black_level_per_channel[0]
        m['white']=raw.white_level
        im=Image.open(jpg)
        assert im.size==(m['width'],m['height']) and not im.getexif()
        im=thumbnail(im)
        m['medianDisplayY']=float(np.median(np.asarray(im)@[.2126,.7152,.0722]))
        if i<8:
            # Independent comparison ONLY. LibRaw AHD with linear output, no auto brightness.
            ref=raw.postprocess(use_camera_wb=True,use_auto_wb=False,no_auto_bright=True,
                adjust_maximum_thr=0.,gamma=(1,1),output_bps=16,output_color=rawpy.ColorSpace.sRGB,
                demosaic_algorithm=rawpy.DemosaicAlgorithm.AHD,highlight_mode=1,user_flip=0)
            gains=np.array(raw.camera_whitebalance[:3])
            a=ref[::8,::8].astype(float)/65535*gains.max()/gains.min()*2**m['baselineEV']
            y=a@[.2126,.7152,.0722]
            m['referenceMeanYNoShading']=float(y.mean())
            t=np.where(y<=.5,y,1-.25/np.maximum(y,1e-8))
            a=np.clip(a*(t/np.maximum(y,1e-8))[...,None],0,1)
            a=np.where(a<.0031308,a*12.92,1.055*a**(1/2.4)-.055)
            other=thumbnail(Image.fromarray(np.uint8(np.rint(255*a))).transpose(Image.Transpose.ROTATE_270))
            x,y=(i%2)*490,(i//2)*332
            ImageDraw.Draw(sheet).text((x+5,y+4),f'{src.stem}    PureRAW                       LibRaw AHD (no shading)',fill='white')
            sheet.paste(im,(x,y+24));sheet.paste(other,(x+242,y+24))
            sheet.save(out/'comparison.jpg',quality=94)
    return dict(file=src.name,**m)

if __name__=='__main__':
    tests()
    count=int(sys.argv[1]) if len(sys.argv)>1 else 0
    if count==0: sys.exit(0)
    paths=sorted((base/'samples/field-v092').glob('*.dng'))
    if not 0 < count <= len(paths):
        sys.exit(f'Requested {count} field files, found {len(paths)} in samples/field-v092')
    paths=sorted(paths,key=lambda p: p.stat().st_size)
    paths=paths[::6]+[p for p in paths if p not in paths[::6]]
    sheet=Image.new('RGB',(980,1328),'#17191b')
    rows=[]
    for i,p in enumerate(paths[:count]):
        row=evaluate(p,i,sheet)
        rows.append(row)
        print(i,p.name,row['totalMs'],row['processPeakKiB'],flush=True)
        with (out/'results.csv').open('w',newline='') as f:
            writer=csv.DictWriter(f,fieldnames=list(rows[0]))
            writer.writeheader();writer.writerows(rows)
