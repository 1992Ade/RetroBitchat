# Génère l icône RetroBitchat : python3 tools/make_icon.py App/Resources/Assets.xcassets/AppIcon.appiconset
import sys
from PIL import Image, ImageDraw
S=1024; G=16; C=S//G  # grille 16x16, cellules de 64 px
img=Image.new("RGB",(S,S),(10,16,13)); d=ImageDraw.Draw(img)
green=(40,255,140); dim=(16,90,52); dark=(10,16,13)
# bulle (fond plein), coins en escalier
bubble=set()
for r in range(3,12):
    for c in range(2,14):
        if (r in (3,11) and c in (2,13)): continue
        bubble.add((r,c))
for p in [(12,4),(12,5),(13,4)]: bubble.add(p)   # queue
for (r,c) in bubble: d.rectangle([c*C,r*C,(c+1)*C-1,(r+1)*C-1],fill=green)
# trois nœuds du mesh reliés (en creux dans la bulle)
nodes=[(5,4),(5,11),(9,7)]
link=[(5,5),(5,6),(5,7),(5,8),(5,9),(5,10),(6,4),(7,5),(8,6),(6,11),(7,10),(8,9)]
ctr=lambda n:((n[1]+.5)*C,(n[0]+.5)*C)
for a,b in [(0,1),(0,2),(1,2)]: d.line([ctr(nodes[a]),ctr(nodes[b])],fill=dark,width=24)
for (r,c) in nodes: d.rectangle([c*C,r*C,(c+1)*C-1,(r+1)*C-1],fill=dark)
# lignes de balayage CRT
for y in range(0,S,8): d.line([(0,y),(S,y)],fill=None) 
ov=Image.new("RGBA",(S,S),(0,0,0,0)); od=ImageDraw.Draw(ov)
for y in range(0,S,16): od.rectangle([0,y,S,y+3],fill=(0,0,0,28))
img=Image.alpha_composite(img.convert("RGBA"),ov).convert("RGB")
out=sys.argv[1]; img.save(out+"/AppIcon-1024.png")
import json
specs=[("iphone",20,2),("iphone",20,3),("iphone",29,2),("iphone",29,3),("iphone",40,2),("iphone",40,3),("iphone",60,2),("iphone",60,3),
       ("ipad",20,1),("ipad",20,2),("ipad",29,1),("ipad",29,2),("ipad",40,1),("ipad",40,2),("ipad",76,1),("ipad",76,2),("ipad",83.5,2)]
images=[]
for idiom,pt,sc in specs:
    px=int(round(pt*sc)); name=f"AppIcon-{pt}@{sc}x-{idiom}.png"
    img.resize((px,px),Image.LANCZOS).save(out+"/"+name)
    images.append({"idiom":idiom,"size":f"{pt}x{pt}".replace(".0",""),"scale":f"{sc}x","filename":name})
images.append({"idiom":"ios-marketing","size":"1024x1024","scale":"1x","filename":"AppIcon-1024.png"})
json.dump({"images":images,"info":{"version":1,"author":"xcode"}},open(out+"/Contents.json","w"),indent=2)
