import sys, os, json
os.environ["QT_QPA_PLATFORM"]="offscreen"
sys.path.insert(0,"/home/user/gotit-windows/app")
from PySide6.QtWidgets import QApplication
app=QApplication([])
import model, safehtml, store, canvas
doc=json.load(open(sys.argv[1]))
r={"id":doc["id"],"kind":doc["kind"],"title":doc["title"],"created":doc["createdAt"],"updated":doc["updatedAt"],"json":json.dumps(doc)}
rej=[]
d=store._restored_document(r,rej); assert d, rej
d2=safehtml.clean_document(d)
for k in ("story",):
    print("story html changed by safehtml:", d2["story"]["html"]!=d["story"]["html"])
for b1,b2 in zip(d["blocks"],d2["blocks"]):
    if b1.get("html")!=b2.get("html"): print("block html changed", b1["kind"])
d2=model.normalize(d2)
class Assets:
    def image(self,*a): return None
    def pdf_page(self,*a): return None
    def pdf_page_size(self,*a): return None
    def __getattr__(self,n): return lambda *a,**k: None
sc=canvas.CanvasScene(d2, Assets())
plain=sc.story.document().toPlainText()
print("story equal:", plain==d["story"]["text"])
if plain!=d["story"]["text"]:
    print(repr(plain[:300])); print(repr(d["story"]["text"][:300]))
for bid,it in sc.items_by_id.items():
    st=it.state()
    print(st["kind"], repr((st.get("text") or "")[:40]), st.get("rows"), st.get("cells"))
# formatting checks in story
doc_=sc.story.document()
b=doc_.begin(); i=0
while b.isValid() and i<20:
    bf=b.blockFormat()
    lst=b.textList()
    print(i, repr(b.text()[:25]), "align",int(bf.alignment().value) if hasattr(bf.alignment(),'value') else bf.alignment(), "list", lst.format().style() if lst else None, "marker", bf.marker(), "head", bf.headingLevel(), "pb", bf.pageBreakPolicy(), "ml", bf.leftMargin(), "ti", bf.textIndent(), "state", b.userState())
    b=b.next(); i+=1
