# Conferência com o Got It! para Windows

Rodam o lado do Windows (o próprio app, em Python/PySide6) contra o que o iPhone grava. Precisam de um clone
do gotit-windows em `/home/user/gotit-windows` e do ambiente dele (requirements).

- `windows_reads_export.py <export.json>`: a nota exportada pelo iPhone (teste `dumpExportForWindows`,
  `GOTIT_EXPORT=…`) aberta pelo editor do Windows (CanvasScene): texto, formatação e objetos.
- `windows_side.py <pasta> sync|edit [vault]`: o Windows sincroniza com a pasta da nuvem que o iPhone
  escreveu (teste `interopWithWindows`, `GOTIT_INTEROP=<pasta> GOTIT_INTEROP_STEP=write|read`,
  `GOTIT_INTEROP_VAULT=1` com cofre). Com cofre, o Windows adota o cofre da nuvem como em nuvem_ui.adopt_vault.
