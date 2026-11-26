# make flat label renders look like phone photos: on cardboard, tilt, perspective, blur, light, noise, JPEG
import sys,random,glob,numpy as np
from PIL import Image,ImageFilter,ImageEnhance
random.seed(11)
for f in sorted(glob.glob('img/synth/*_flat.png')):
    lab=Image.open(f).convert('RGB'); W,H=1280,960
    bg=np.zeros((H,W,3),np.uint8); base=np.array([196,160,112])+np.random.randint(-15,15,3)
    bg[:]=base; bg=(bg+np.random.normal(0,8,(H,W,3))).clip(0,255).astype(np.uint8); bg=Image.fromarray(bg)
    s=random.uniform(1.2,1.6); lab=lab.resize((int(lab.width*s),int(lab.height*s)))
    lab=lab.rotate(random.uniform(-14,14),expand=True,fillcolor=tuple(base))
    if lab.width>W-40 or lab.height>H-40:
        r=min((W-40)/lab.width,(H-40)/lab.height); lab=lab.resize((int(lab.width*r),int(lab.height*r)))
    bg.paste(lab,(random.randint(0,W-lab.width),random.randint(0,H-lab.height)))
    # perspective
    d=random.uniform(0,60); coeffs=[1,random.uniform(-0.05,0.05),0,random.uniform(-0.05,0.05),1,0,random.uniform(-0.00008,0.00008),random.uniform(-0.00008,0.00008)]
    bg=bg.transform((W,H),Image.PERSPECTIVE,coeffs,Image.BILINEAR,fillcolor=tuple(base))
    # lighting gradient
    g=np.linspace(random.uniform(0.7,1.0),random.uniform(0.9,1.15),W)[None,:,None]; a=np.array(bg).astype(float)*g
    bg=Image.fromarray(a.clip(0,255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(random.uniform(0.3,1.6)))
    bg=ImageEnhance.Contrast(bg).enhance(random.uniform(0.8,1.05))
    bg.save(f.replace('_flat.png','.jpg'),quality=random.randint(70,88))
print('ok')
