# Synthetic forwarding-warehouse labels with ground truth. All names/addresses fake.
import json, random, string
random.seed(7)
first=["Amina","Lucas","Sofia","Kenji","Fatima","Omar","Elena","Marco","Priya","Yusuf","Chloe","Mateo","Hana","Leila","Ivan","Noah","Zara","Daniel","Mei","Karim"]
last=["Haddad","Okafor","Silva","Tanaka","Benali","Kowalski","Rossi","Nguyen","Mendes","Petrov","Laurent","Schmidt","Ali","Costa","Moreau","Park","Ibrahim","Novak","Reyes","Santos"]
senders=[("Northwind Outfitters","1420 Commerce Pkwy","Louisville","KY","40218"),("Bluepeak Electronics","88 Harbor Rd","Reno","NV","89502"),("Cedar & Pine Home","2301 Market St","Columbus","OH","43215"),("Brightlane Beauty","540 W Elm Ave","Ontario","CA","91761"),("Summit Sports Supply","77 Ridge Dr","Memphis","TN","38118"),("Lumen Books","19 Library Ln","Nashville","TN","37203")]
carriers=["UPS","FedEx","USPS","DHL","OnTrac"]
def trk(c):
    if c=="UPS": return "1Z"+''.join(random.choices(string.ascii_uppercase+string.digits,k=6))+''.join(random.choices(string.digits,k=10))
    if c=="FedEx": return ''.join(random.choices(string.digits,k=12))
    if c=="USPS": return "9405"+''.join(random.choices(string.digits,k=18))
    if c=="DHL": return ''.join(random.choices(string.digits,k=10))
    return "D"+''.join(random.choices(string.digits,k=14))
labels=[]
for i in range(30):
    c=random.choice(carriers); s=random.choice(senders)
    suite=f"VBX-{random.randint(10000,99999)}"
    l=dict(id=f"L{i:02d}",carrier=c,tracking=trk(c),recipient=f"{random.choice(first)} {random.choice(last)}",suite=suite,
           street="2100 NW Front Ave", city="Portland", state="OR", zip="97209",
           sender=s[0], sender_addr=f"{s[1]}, {s[2]}, {s[3]} {s[4]}", weight=f"{random.randint(1,40)}.{random.randint(0,9)} LB",
           service=random.choice(["GROUND","2ND DAY AIR","PRIORITY MAIL","EXPRESS SAVER","HOME DELIVERY"]),
           fragile=random.random()<0.3)
    labels.append(l)
json.dump(labels,open("img/synth/truth.json","w"),indent=1)
def html(l):
    bar=''.join(f'<span style="display:inline-block;height:70px;width:{random.choice([1,2,3,4])}px;margin-right:{random.choice([1,2,3])}px;background:#000"></span>' for _ in range(90))
    frag='<div style="border:4px solid #c00;color:#c00;font:bold 28px Arial;padding:4px 10px;display:inline-block;margin-top:8px">FRAGILE - HANDLE WITH CARE</div>' if l["fragile"] else ''
    return f'''<html><body style="margin:0;background:#fff"><div id=lab style="width:600px;border:3px solid #000;font-family:Arial;padding:14px;background:#fff">
<div style="display:flex;justify-content:space-between;font-size:14px"><div><b>FROM:</b> {l["sender"]}<br>{l["sender_addr"]}</div><div style="text-align:right">{l["weight"]}<br>1 OF 1</div></div>
<hr style="border:2px solid #000"><div style="font-size:15px"><b>SHIP TO:</b></div>
<div style="font-size:24px;font-weight:bold;line-height:1.25;margin-left:30px">{l["recipient"].upper()}<br>{l["suite"]}<br>{l["street"].upper()}<br>{l["city"].upper()} {l["state"]} {l["zip"]}</div>
<hr style="border:2px solid #000"><div style="font:bold 34px Arial">{l["carrier"].upper()} {l["service"]}</div>
<div style="font-size:16px">TRACKING #: {' '.join(l["tracking"][j:j+4] for j in range(0,len(l["tracking"]),4))}</div><div style="margin-top:8px">{bar}</div>{frag}
</div></body></html>'''
for l in labels: open(f"img/synth/{l['id']}.html","w").write(html(l))
print(len(labels))
