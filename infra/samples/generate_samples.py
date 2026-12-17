# Writes the sample catalog for each business type to the backend and to the demo app (same files). Run: python3 infra/samples/generate_samples.py
import json, os
ROOT=os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
def ean(body12):
    s=sum(int(d)*(3 if i%2 else 1) for i,d in enumerate(body12)); return body12+str((10-s%10)%10)
n=[0]
def bc():
    n[0]+=1; return ean("622%09d"%(100000+n[0]))
def P(name, price, **k):
    d={"name":name,"price":price}; d.update(k); return d
def grp(id,name,mn,mx,opts): return {"id":id,"name":name,"min":mn,"max":mx,"options":[dict(zip(["id","name","price","units"],o)) for o in opts]}
size=grp("size","Size",1,1,[("r","Regular",0),("l","Large",1500)])
extras=grp("extras","Extras",0,3,[("cheese","Extra cheese",1000),("egg","Egg",800),("jalapeno","Jalapeño",500)])
sugar=grp("sugar","Sugar",1,1,[("none","No sugar",0),("med","Medium",0),("sweet","Sweet",0)])
out={}
tables=[]
for i in range(1,9): tables.append({"name":str(i),"seats":6 if i%4==0 else 4,"shape":"ROUND" if i%3==0 else "SQUARE","x":80+((i-1)%4)*230,"y":90+((i-1)//4)*250})
out["RESTAURANT"]={"categories":[
 {"name":"Grills","color":"#E4572E","products":[P("Mixed grill plate",32000,options=[dict(extras,options=extras["options"][:1])]),P("Chicken shish tawook",21000,options=[size]),P("Kofta sandwich",9500,options=[extras])]},
 {"name":"Egyptian classics","color":"#F3A712","products":[P("Koshari",6500,options=[size]),P("Ful medames",4000,options=[extras]),P("Ta'ameya plate",4500),P("Molokhia with rice",11000)]},
 {"name":"Drinks","color":"#29335C","products":[P("Fresh mango juice",6000,station="BAR",options=[size]),P("Turkish coffee",3500,station="BAR",options=[sugar]),P("Mint tea",2500,station="BAR",options=[sugar]),P("Mineral water",1500,station="NONE",trackStock=True,stockQty=48,reorderLevel=12,barcode=bc())]},
 {"name":"Desserts","color":"#669BBC","products":[P("Om Ali",7500),P("Basbousa",5000)]}],
 "floors":[{"name":"Main hall","tables":tables},{"name":"Terrace","tables":[{"name":"T%d"%i,"seats":2,"shape":"ROUND","x":120+(i-1)*220,"y":220} for i in range(1,5)]}]}
csize=grp("size","Size",1,1,[("s","Small",0),("m","Medium",1000),("l","Large",2000)])
milk=grp("milk","Milk",0,1,[("oat","Oat milk",1500),("lf","Low-fat milk",0)])
shot=grp("shot","Extras",0,2,[("shot","Extra shot",1200),("syrup","Vanilla syrup",800)])
out["CAFE"]={"categories":[
 {"name":"Coffee","color":"#6F4E37","products":[P("Espresso",4000,station="BAR",options=[shot]),P("Cappuccino",6500,station="BAR",options=[csize,milk,shot]),P("Caffè latte",7000,station="BAR",options=[csize,milk,shot]),P("Spanish latte",8000,station="BAR",options=[csize,milk]),P("Turkish coffee",3500,station="BAR",options=[sugar])]},
 {"name":"Tea and more","color":"#2E8B57","products":[P("Mint tea",2500,station="BAR",options=[sugar]),P("Hot chocolate",6000,station="BAR",options=[csize,milk]),P("Iced tea",5000,station="BAR")]},
 {"name":"Cold drinks","color":"#1E90FF","products":[P("Iced latte",7500,station="BAR",options=[csize,milk,shot]),P("Mango smoothie",7000,station="BAR"),P("Mineral water",1500,station="NONE",trackStock=True,stockQty=40,reorderLevel=10,barcode=bc())]},
 {"name":"Bakery","color":"#D2691E","products":[P("Butter croissant",4500,station="NONE",trackStock=True,stockQty=18,reorderLevel=5),P("Chocolate muffin",5000,station="NONE",trackStock=True,stockQty=4,reorderLevel=5),P("Cheese sandwich",7500,station="KITCHEN")]}]}
def kg(name,price,code,stock,reorder=None): 
    d=P(name,price,unit="KG",station="NONE",barcode=code,trackStock=True,stockQty=stock)
    if reorder: d["reorderLevel"]=reorder
    return d
def item(name,price,stock,reorder=5,**k): return P(name,price,station="NONE",barcode=bc(),trackStock=True,stockQty=stock,reorderLevel=reorder,**k)
out["GROCERY"]={"categories":[
 {"name":"Fruit and vegetables","color":"#4CAF50","products":[kg("Tomatoes",1800,"2000101",40000,5000),kg("Cucumbers",2200,"2000102",25000,5000),kg("Potatoes",1500,"2000103",60000,10000),kg("Bananas",3500,"2000104",3000,5000),kg("Red apples",6500,"2000105",18000,5000)]},
 {"name":"Dairy","color":"#2196F3","products":[item("Full-cream milk 1 L",4500,30,10),item("Plain yoghurt 105 g",900,48,12),kg("White cheese (Istanbuli)",16000,"2000201",8000,2000),item("Butter 200 g",9500,3,5)]},
 {"name":"Pantry","color":"#FF9800","products":[item("Egyptian rice 1 kg",3800,40),item("Pasta 400 g",1800,60),item("Sugar 1 kg",3500,35),item("Sunflower oil 1 L",8500,20),item("Black tea 250 g",7000,12)]},
 {"name":"Drinks and snacks","color":"#9C27B0","products":[item("Mineral water 1.5 L",1000,96,24),item("Cola 1 L",2500,36,12),item("Potato chips",1000,50,10)]}]}
pack=lambda strip,box,units: grp("pack","Pack",1,1,[("strip","Strip",strip,1),("box","Box (%d strips)"%units,box,units)])
def med(name,strip,box,units,batches,rx=False,reorder=6):
    return P(name,0,station="NONE",barcode=bc(),trackStock=True,trackBatches=True,needsPrescription=rx,reorderLevel=reorder,options=[pack(strip,box,units)],online=not rx,batches=batches)
def B(no,days,qty): return {"batchNo":no,"expiresInDays":days,"qty":qty}
out["PHARMACY"]={"categories":[
 {"name":"Pain and fever","color":"#E53935","products":[med("Paracetamol 500 mg",1500,4200,3,[B("PC2411",25,6),B("PC2503",420,30)]),med("Ibuprofen 400 mg",2200,6000,3,[B("IB2502",300,18)]),med("Cold and flu tablets",2800,5400,2,[B("CF2409",-5,4),B("CF2506",380,20)])]},
 {"name":"Prescription","color":"#5E35B1","products":[med("Amoxicillin 500 mg",3500,6800,2,[B("AX2504",250,16)],rx=True),med("Metformin 850 mg",1800,5100,3,[B("MF2505",500,24)],rx=True),med("Amlodipine 5 mg",2400,6900,3,[B("AM2503",45,9)],rx=True)]},
 {"name":"Vitamins","color":"#43A047","products":[P("Vitamin C 1000 mg effervescent",9500,station="NONE",barcode=bc(),trackStock=True,trackBatches=True,reorderLevel=4,batches=[B("VC2507",600,15)]),P("Vitamin D3 drops",12000,station="NONE",barcode=bc(),trackStock=True,trackBatches=True,reorderLevel=3,batches=[B("VD2502",200,2)])]},
 {"name":"Baby and personal care","color":"#00ACC1","products":[item("Baby diapers size 3 (40)",32000,10,4),item("Hand sanitiser 250 ml",6500,25),item("Sunscreen SPF 50",28500,6,3),item("Toothpaste 100 ml",4500,30)]}]}
def variants(groups, stock):
    import itertools
    keys=[]
    for combo in itertools.product(*[[(g["id"],o["id"]) for o in g["options"]] for g in groups]):
        keys.append(",".join("%s:%s"%c for c in combo))
    return [{"key":k,"barcode":bc(),"stock":stock(i)} for i,k in enumerate(keys)]
tsize=grp("size","Size",1,1,[("s","S",0),("m","M",0),("l","L",0),("xl","XL",2000)])
colour=grp("colour","Colour",1,1,[("black","Black",0),("white","White",0),("navy","Navy",0)])
waist=grp("waist","Waist",1,1,[("30","30",0),("32","32",0),("34","34",0),("36","36",0)])
shoe=grp("size","Size",1,1,[(str(s),str(s),0) for s in range(40,45)])
def var(name,price,groups,stock,**k): return P(name,price,station="NONE",options=groups,trackStock=True,reorderLevel=2,variants=variants(groups,stock),**k)
out["RETAIL"]={"categories":[
 {"name":"T-shirts","color":"#263238","products":[var("Cotton T-shirt",25000,[tsize,colour],lambda i:[6,8,0,8,5,3,7,2,1,5,4,3][i]),var("Polo shirt",45000,[tsize,colour],lambda i:3 if i%4 else 1)]},
 {"name":"Trousers","color":"#3949AB","products":[var("Slim jeans",65000,[waist],lambda i:[4,6,5,1][i]),var("Chino trousers",55000,[waist],lambda i:3)]},
 {"name":"Shoes","color":"#6D4C41","products":[var("Canvas sneakers",80000,[shoe],lambda i:[2,4,5,3,1][i])]},
 {"name":"Accessories","color":"#F4511E","products":[item("Baseball cap",15000,12,3),item("Socks (3 pairs)",12000,20,5),item("Leather belt",30000,8,2)]}]}
def svc(name,price,mins,**k): return P(name,price,kind="SERVICE",durationMinutes=mins,station="NONE",**k)
out["SERVICES"]={"categories":[
 {"name":"Hair","color":"#8E24AA","products":[svc("Haircut",15000,30),svc("Haircut and beard",22000,45),svc("Kids haircut",10000,20),svc("Hair colour",45000,90)]},
 {"name":"Beard and face","color":"#00897B","products":[svc("Beard trim",8000,15),svc("Hot towel shave",12000,30),svc("Facial cleansing",35000,60)]},
 {"name":"Products","color":"#546E7A","products":[item("Hair wax 100 ml",18000,10,3),item("Beard oil 30 ml",22000,6,2)]}],
 "staff":[{"name":"Karim","role":"CASHIER","bookable":True},{"name":"Youssef","role":"WAITER","bookable":True}]}
out["OTHER"]={"categories":[
 {"name":"Products","color":"#455A64","products":[item("Notebook A5",3500,40,10),item("Ballpoint pens (10)",4500,25,5),item("Phone charger cable",9000,12,4),item("Batteries AA (4)",6000,18,5)]},
 {"name":"Services","color":"#F57C00","products":[P("Printing (per page)",200,station="NONE"),P("Photocopy (per page)",100,station="NONE"),P("Lamination",1500,station="NONE")]}]}
for k,v in out.items():
    v["type"]=k
    for dirp in [os.path.join(ROOT,"backend/src/main/resources/pos-samples"),os.path.join(ROOT,"packages/swntq_core/assets/samples")]:
        os.makedirs(dirp,exist_ok=True)
        open(os.path.join(dirp,k.lower()+".json"),"w").write(json.dumps(v,indent=1,ensure_ascii=False)+"\n")
print("ok", n[0])
