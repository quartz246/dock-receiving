import json,re,sys
truth={t['id']:t for t in json.load(open('img/synth/truth.json'))}
rows=[json.loads(l) for l in open(sys.argv[1]) if l.startswith('{')]
norm=lambda s: re.sub(r'[^A-Z0-9]','',str(s).upper())
fields=['carrier','tracking','recipient','suite','zip','sender','weight','fragile']
ok={f:0 for f in fields}; n=0; allok=0; ms=[]
for r in rows:
    t=truth[r['f'][:3]]; n+=1; ms.append(r['infer_ms'])
    try: p=json.loads(r['txt'])
    except Exception: continue
    good=True
    for f in fields:
        if f=='carrier': g=norm(t['carrier']) in norm(p.get('carrier','')) or norm(p.get('carrier','')).startswith(norm(t['carrier'])[:4])
        elif f=='fragile': g=bool(p.get('fragile'))==t['fragile']
        elif f=='weight': g=norm(p.get('weight',''))[:4]==norm(t['weight'])[:4] and norm(t['weight']).rstrip('LB') in norm(p.get('weight',''))
        else: g=norm(p.get(f,''))==norm(t[f])
        ok[f]+=g; good&=g
        if not g and f in('tracking','suite','recipient'): print(r['f'],f,'truth=',t[f],'got=',p.get(f))
    allok+=good
print(f"n={n}  median infer {sorted(ms)[len(ms)//2]/1000:.1f}s")
for f in fields: print(f"{f:10s} {ok[f]}/{n}")
print(f"all fields right: {allok}/{n}")
