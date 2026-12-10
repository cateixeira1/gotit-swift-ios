"""Builds sample.docx, the Word document the reader's tests open (python-docx 1.2).

Run from this folder: python3 make_sample.py. python-docx writes what Word writes for these
features; a footnote, a floating picture and tracked changes are added to the XML by hand.
"""
import io, struct, zipfile, zlib
from docx import Document
from docx.enum.section import WD_SECTION
from docx.enum.text import WD_ALIGN_PARAGRAPH, WD_BREAK, WD_COLOR_INDEX
from docx.oxml.ns import qn
from docx.oxml import OxmlElement
from docx.shared import Cm, Pt, RGBColor


def png(width, height, rgb):
    raw = b"".join(b"\x00" + bytes(rgb) * width for _ in range(height))
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


doc = Document()
doc.core_properties.title = "Contrato de teste"
section = doc.sections[0]
section.page_width, section.page_height = Cm(21), Cm(29.7)
section.top_margin, section.bottom_margin = Cm(2.5), Cm(2)
section.left_margin, section.right_margin = Cm(3), Cm(2)
header = section.header.paragraphs[0]
header.text = "Escritório Teste"
header.alignment = WD_ALIGN_PARAGRAPH.CENTER
footer = section.footer.paragraphs[0]
footer.alignment = WD_ALIGN_PARAGRAPH.RIGHT
run = footer.add_run()
for kind, text in (("begin", None), (None, " PAGE "), ("separate", None), (None, None), ("end", None)):
    if kind:
        el = OxmlElement("w:fldChar"); el.set(qn("w:fldCharType"), kind); run._r.append(el)
    elif text:
        el = OxmlElement("w:instrText"); el.set(qn("xml:space"), "preserve"); el.text = text; run._r.append(el)

doc.add_paragraph("Contrato de locação", style="Title")
doc.add_paragraph("Cláusulas", style="Heading 1")
p = doc.add_paragraph("Texto ")
p.add_run("negrito").bold = True
p.add_run(" e ")
p.add_run("itálico").italic = True
r = p.add_run(" sublinhado"); r.underline = True
r = p.add_run(" vermelho"); r.font.color.rgb = RGBColor(0xFF, 0, 0)
r = p.add_run(" marcado"); r.font.highlight_color = WD_COLOR_INDEX.YELLOW
r = p.add_run(" grande"); r.font.size = Pt(14); r.font.name = "Arial"
p.add_run(" e um ")
# Hyperlink to an external address.
rel = doc.part.relate_to("https://example.com/contrato", "http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink", is_external=True)
link = OxmlElement("w:hyperlink"); link.set(qn("r:id"), rel)
lr = OxmlElement("w:r"); lt = OxmlElement("w:t"); lt.text = "site"; lr.append(lt); link.append(lr); p._p.append(link)

p = doc.add_paragraph("Parágrafo justificado com recuo de primeira linha e espaçamento de um e meio.")
p.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY
p.paragraph_format.first_line_indent = Cm(1.25)
p.paragraph_format.space_after = Pt(6)
p.paragraph_format.line_spacing = 1.5

for text in ("Primeiro item", "Segundo item"):
    doc.add_paragraph(text, style="List Bullet")
for text in ("Um", "Dois", "Três"):
    doc.add_paragraph(text, style="List Number")
doc.add_paragraph("☐ Pendente")
doc.add_paragraph("☑ Feito")

table = doc.add_table(rows=3, cols=3)
table.style = "Table Grid"
for r_i in range(3):
    for c_i in range(3):
        table.cell(r_i, c_i).text = f"L{r_i}C{c_i}"
table.cell(1, 0).merge(table.cell(1, 1))
shade = OxmlElement("w:shd"); shade.set(qn("w:val"), "clear"); shade.set(qn("w:color"), "auto"); shade.set(qn("w:fill"), "FFFF00")
table.cell(2, 2)._tc.get_or_add_tcPr().append(shade)
header_row = table.rows[0]._tr.get_or_add_trPr()
header_row.append(OxmlElement("w:tblHeader"))

p = doc.add_paragraph("Valor:\tR$ 10")
p.paragraph_format.tab_stops.add_tab_stop(Cm(8))
p = doc.add_paragraph("Com nota")
p.alignment = WD_ALIGN_PARAGRAPH.LEFT

picture = io.BytesIO(png(40, 20, (0, 128, 255)))
doc.add_picture(picture, width=Cm(4))
doc.paragraphs[-1].alignment = WD_ALIGN_PARAGRAPH.CENTER

p = doc.add_paragraph("Antes da quebra")
p.add_run().add_break(WD_BREAK.PAGE)
p.add_run("depois da quebra")
doc.add_paragraph("Segunda página", style="Heading 2")
p = doc.add_paragraph("Texto ao lado da figura solta.")
p.add_run().add_picture(io.BytesIO(png(20, 20, (255, 0, 0))), width=Cm(2))
doc.add_paragraph("Apagado e inserido.")

buffer = io.BytesIO()
doc.save(buffer)

# Hand-made parts: a footnote on "Com nota", the second picture floating, a tracked deletion.
src = zipfile.ZipFile(io.BytesIO(buffer.getvalue()))
out = zipfile.ZipFile("sample.docx", "w", zipfile.ZIP_DEFLATED)
W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'
for item in src.infolist():
    data = src.read(item.filename)
    if item.filename == "word/document.xml":
        xml = data.decode()
        xml = xml.replace("<w:t>Com nota</w:t></w:r>",
                          '<w:t>Com nota</w:t></w:r><w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr><w:footnoteReference w:id="1"/></w:r>', 1)
        # The second picture (the last <wp:inline>) becomes a floating one, 3 cm from the page's left.
        start = xml.rfind("<wp:inline")
        end = xml.find("</wp:inline>", start) + len("</wp:inline>")
        inline = xml[start:end]
        body = inline[inline.find(">") + 1:-len("</wp:inline>")]
        anchor = ('<wp:anchor distT="0" distB="0" distL="114300" distR="114300" simplePos="0" relativeHeight="1" behindDoc="0" locked="0" '
                  'layoutInCell="1" allowOverlap="1" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
                  'xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><wp:simplePos x="0" y="0"/>'
                  '<wp:positionH relativeFrom="page"><wp:posOffset>1080000</wp:posOffset></wp:positionH>'
                  '<wp:positionV relativeFrom="paragraph"><wp:posOffset>127000</wp:posOffset></wp:positionV>')
        extent_end = body.find("/>", body.find("<wp:extent")) + 2
        body = body[:extent_end] + '<wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapSquare wrapText="bothSides"/>' + body[extent_end:].replace('<wp:effectExtent l="0" t="0" r="0" b="0"/>', "", 1)
        xml = xml[:start] + anchor + body + "</wp:anchor>" + xml[end:]
        xml = xml.replace("<w:t>Apagado e inserido.</w:t></w:r>",
                          '<w:t>Apagado e inserido.</w:t></w:r><w:del w:id="9" w:author="T" w:date="2026-01-01T00:00:00Z"><w:r><w:delText> sumiu</w:delText></w:r></w:del>'
                          '<w:ins w:id="10" w:author="T" w:date="2026-01-01T00:00:00Z"><w:r><w:t> ficou</w:t></w:r></w:ins>', 1)
        data = xml.encode()
    elif item.filename == "word/_rels/document.xml.rels":
        data = data.replace(b"</Relationships>", b'<Relationship Id="rIdNotes" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footnotes" Target="footnotes.xml"/></Relationships>')
    elif item.filename == "[Content_Types].xml":
        data = data.replace(b"</Types>", b'<Override PartName="/word/footnotes.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footnotes+xml"/></Types>')
    out.writestr(item, data)
out.writestr("word/footnotes.xml", f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:footnotes {W}>'
             '<w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:separator/></w:r></w:p></w:footnote>'
             '<w:footnote w:id="1"><w:p><w:r><w:footnoteRef/></w:r><w:r><w:t xml:space="preserve"> Nota de rodapé.</w:t></w:r></w:p></w:footnote>'
             '</w:footnotes>')
out.close()
