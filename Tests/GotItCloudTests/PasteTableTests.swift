import Foundation
import Testing
import GotItDomain
@testable import GotItCloud

/// Tables copied from Word or Excel arrive as HTML; pasting makes them a table, as on Windows.
@Suite("Colar tabela") struct PasteTableTests {
    static let word = """
    <html xmlns:o="urn:schemas-microsoft-com:office:office"><head><meta charset="utf-8"><style><!-- p.MsoNormal {margin:0cm;} --></style></head>
    <body lang=PT-BR><!--StartFragment--><table class=MsoTableGrid border=1 cellspacing=0 cellpadding=0 style='border-collapse:collapse;border:none'>
     <tr><td width=200 valign=top style='width:150.0pt;border:solid windowtext 1.0pt'><p class=MsoNormal><b>Nome<o:p></o:p></b></p></td>
      <td width=100 valign=top style='width:75.0pt'><p class=MsoNormal><b>Valor</b><o:p></o:p></p></td></tr>
     <tr><td><p class=MsoNormal>Aluguel<o:p></o:p></p></td><td><p class=MsoNormal>R$&nbsp;1.200,00<o:p></o:p></p></td></tr>
    </table><!--EndFragment--></body></html>
    """
    static let excel = """
    <html xmlns:x="urn:schemas-microsoft-com:office:excel"><head><style>.xl65 {mso-number-format:"\\@";}</style></head><body link="#0563C1">
    <table border=0 cellpadding=0 cellspacing=0 width=256 style='border-collapse:collapse;width:192pt'>
    <col width=128 span=2 style='width:96pt'>
    <tr height=20><td height=20 class=xl65 width=128>Mês</td><td width=128>Total</td></tr>
    <tr height=20><td height=20>Janeiro</td><td align=right>10</td></tr>
    <tr height=20><td height=20>Fevereiro</td><td align=right>12</td></tr>
    </table></body></html>
    """

    @Test func wordAndExcelTablesBecomeCells() throws {
        let w = try #require(PastedTable.table(fromHTML: Self.word, width: 400))
        #expect(w.rowCount == 2 && w.columnCount == 2)
        #expect(w.cells[0][0].text.plainText == "Nome" && w.cells[1][1].text.plainText.contains("1.200,00"))
        let e = try #require(PastedTable.table(fromHTML: Self.excel, width: 400))
        #expect(e.rowCount == 3 && e.columnCount == 2)
        #expect(e.cells[2][0].text.plainText == "Fevereiro" && e.cells[0][0].text.plainText == "Mês")
        #expect(abs(e.width - 400) < 0.5 || e.width >= 2 * CanvasTable.minimumColumnWidth)
        #expect(PastedTable.table(fromHTML: "<p>texto</p>", width: 400) == nil)
    }
}
