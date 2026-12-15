import sys, os, json
os.environ["QT_QPA_PLATFORM"]="offscreen"
sys.path.insert(0,"/home/user/gotit-windows/app")
from pathlib import Path
from PySide6.QtWidgets import QApplication
app=QApplication([])
import store as store_mod, nuvem, model, vault as vault_mod
base=Path(sys.argv[1]); step=sys.argv[2]; sealed=len(sys.argv)>3
data=base/"windows-dados"
if vault_mod.Vault.exists(data):
    v=vault_mod.Vault.load(vault_mod.Vault.keyfile_in(data)); assert v.unlock_password("senha muito boa 123")
    st=store_mod.Store(data, vault=v)
else:
    st=store_mod.Store(data)
root=base/"nuvem"/"Got It"
if sealed and not st.sealed:
    # adopt the cloud vault, as nuvem_ui does
    v=vault_mod.Vault.load(root/vault_mod.KEYFILE_NAME)
    assert v.unlock_password("senha muito boa 123")
    v.keyfile=vault_mod.Vault.keyfile_in(st.data_dir); v._save()
    st.attach_vault(v)
s=nuvem.Sync(st, root)
if step=="edit":
    for info in st.list_documents() if hasattr(st,"list_documents") else []:
        pass
    doc=st.load("22222222-0000-4000-8000-000000000001")
    doc["story"]={"html":"","text":"Editado no Windows"}
    st.save(doc)
    n=model.new_document("Feita no Windows"); n["story"]={"html":"","text":"oi do Windows"}
    st.create(n)
r=s.run()
print("WIN", step, r.sent, r.received, r.conflicts, r.media_sent, r.media_received, r.media_waiting, r.rejected)
for row in st.db.execute("SELECT id FROM documents"):
    d=st.load(row["id"]) if hasattr(st,"load") else None
    print("WINNOTE", row["id"], d["title"], repr((d.get("story") or {}).get("text","")[:50]), len(d["blocks"]), "ios" in d, [b["kind"] for b in d["blocks"]][:12])
print("assets ok:", all(st.asset_path(h) for h in st.used_assets()))
