"""Generate an offline A/B viewer and aggregate metrics. No network or third-party JS."""
import csv
import json
from statistics import mean
from proof import OUT, SCENES, NAMES, LABELS
from render import save

PAGE = """<!doctype html>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>PureRAW Lab · Signature 04</title>
<style>
*{box-sizing:border-box}body{margin:auto;max-width:1180px;padding:20px;color:#f3f4f5;background:#171819;font:15px system-ui}
header,nav{display:flex;align-items:center;flex-wrap:wrap;gap:12px;margin:8px 0 18px}
strong,a{color:#a0ded1}strong{letter-spacing:.12em;margin-right:auto}a{text-underline-offset:4px}
select{background:#252728;color:inherit;border:1px solid #606266;padding:8px;border-radius:5px;font:inherit}
figure{margin:0;position:relative;height:65vh;background:#101112;overflow:hidden}
img{width:100%;height:100%;object-fit:contain;position:absolute}#right{clip-path:inset(0 0 0 var(--split))}
i{position:absolute;left:var(--split);top:0;height:100%;width:1px;background:#fff9}
input{width:100%;accent-color:#a0ded1;cursor:ew-resize}
table{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}td,th{padding:8px;text-align:right;border-bottom:1px solid #343637;white-space:nowrap}td:first-child,th:first-child{text-align:left}
p{color:#bdc2c8;line-height:1.55}
</style>
<header><strong>PURERAW LAB &nbsp; / &nbsp; SIGNATURE 04</strong>
<a href="overview.jpg">Six frames</a><a id="sheet">Four-up sheet</a><a href="metrics.csv">CSV</a></header>
<nav><select id="scene" aria-label="Scene"></select>Left<select id="a" aria-label="Left look"></select>
Right<select id="b" aria-label="Right look"></select></nav>
<figure id="stage" style="--split:50%"><img id="left" alt="Left selection"><img id="right" alt="Right selection"><i></i></figure>
<input id="split" aria-label="Wipe position" type="range" min="0" max="100" value="50">
<div style="overflow:auto"><table><thead><tr><th>Full-size PNG</th><th>Mid slope</th><th>Shadow C</th><th>|Δh|</th><th>Room</th><th>ΔE OK</th><th>White</th><th>Black</th></tr></thead><tbody id="stats"></tbody></table></div>
<p>Drag to compare. Select a profile name in the table for the 12 MP image. Hue and distance use Character as reference. Room measures linear channel headroom at p99.9. White counts any channel at 255. Black counts all channels at 0. Lab v2-r2 · as-shot WB · unity gray gain · 0 EV.</p>
<script>
const [scenes,names,labels,rows]=DATA;
const el=id=>document.getElementById(id);
for(const [id,v] of Object.entries(scenes)) el('scene').add(new Option(id+' · '+v[0],id));
for(const s of ['a','b']) labels.forEach((label,i)=>el(s).add(new Option(label,i)));
el('b').value=2;
function update(){
 const key=el('scene').value, url=i=>'renders/'+key+'_'+names[i]+'.png';
 el('sheet').href=key+'.png';
 el('left').src=url(el('a').value);el('right').src=url(el('b').value);
 el('stats').innerHTML=rows.filter(r=>r.capture===key).map((r,i)=>{
 const f=(k,n)=>Number(r[k]).toFixed(n);
 const fields=[f('mid_slope',3),f('shadow_C',4),f('hue_abs_deg',2)+'°',f('headroom_pct',1)+'%',f('mean_dE_OK',4),r.white_pixels,r.black_pixels];
 return '<tr><td><a href="'+url(i)+'">'+labels[i]+'</a></td>'+fields.map(x=>'<td>'+x+'</td>').join('')+'</tr>';
 }).join('');
}
for(const s of ['scene','a','b']) el(s).onchange=update;
el('split').oninput=e=>el('stage').style.setProperty('--split',e.target.value+'%');
update();
</script>"""


if __name__ == "__main__":
    rows = list(csv.DictReader((OUT/"metrics.csv").open()))
    assert len(rows) == 24
    (OUT/"index.html").write_text(PAGE.replace("DATA", json.dumps([SCENES,NAMES,LABELS,rows])), encoding="utf8")
    fields = ["mid_slope","shadow_C","hue_abs_deg","headroom_pct","mean_dE_OK"]
    summary = []
    for name in NAMES:
        group = [r for r in rows if r["profile"] == name]
        r = {k:mean(float(a[k]) for a in group) for k in fields}
        for k in ("white_pixels","black_pixels","pixels"):
            r[k] = sum(int(a[k]) for a in group)
        r["profile"] = name
        summary.append(r)
        print(name, {k:round(r[k],5) for k in fields}, "black",r["black_pixels"])
    save("summary.csv",summary)
    pairs = list(csv.DictReader((OUT/"pairwise.csv").open()))
    for a,b in dict.fromkeys((q["first"],q["second"]) for q in pairs):
        print(a,b,mean(float(q["mean_dE_OK"]) for q in pairs if q["first"]==a and q["second"]==b))
