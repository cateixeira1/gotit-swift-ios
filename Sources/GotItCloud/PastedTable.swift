import Foundation
import GotItDomain

/// A table copied from Word, Excel or a web page (HTML on the pasteboard) becomes a table block,
/// as pasting does in Got It! for Windows. Read with the same HTML reader as the Windows notes.
public enum PastedTable {
    /// The first table in the HTML, `width` points wide; nil when the HTML has none.
    public static func table(fromHTML html: String, width: Double) -> CanvasTable? {
        guard html.range(of: "<table", options: .caseInsensitive) != nil else { return nil }
        // Word's conditional comments and <style> carry no cells.
        var clean = html
        for pattern in ["<!--\\[if[\\s\\S]*?<!\\[endif\\]-->", "<style[\\s\\S]*?</style>", "<head[\\s\\S]*?</head>", "</?o:p>"] {
            clean = clean.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        guard let found = QtHTML.read(clean).objects.first(where: { if case .table = $0.kind { true } else { false } }),
              case .table(let t) = found.kind else { return nil }
        var cells = Array(t.cells.prefix(CanvasTable.maximumRows))
        let columns = min(CanvasTable.maximumColumns, cells.map(\.count).max() ?? 0)
        guard !cells.isEmpty, columns > 0 else { return nil }
        cells = cells.map { Array($0.prefix(columns)) + Array(repeating: TableCell(), count: max(0, columns - $0.count)) }
        let total = max(Double(columns) * CanvasTable.minimumColumnWidth, width)
        var table = CanvasTable(rows: cells.count, columns: columns, width: total, rowHeight: 28, headerRow: false,
                                borderColor: "#9CA3AF", borderWidth: 1)
        if let fractions = t.columnFractions, fractions.count == columns {
            table.columnWidths = fractions.map { max(CanvasTable.minimumColumnWidth, $0 * total) }
        }
        table.cells = cells
        // Rows grow with the longest cell (about 7 points a character, 16 a line).
        for (r, row) in cells.enumerated() {
            var lines = 1
            for (c, cell) in row.enumerated() {
                let perLine = max(1, Int(table.columnWidths[c] / 7))
                let count = cell.text.plainText.split(separator: "\n", omittingEmptySubsequences: false)
                    .reduce(0) { $0 + max(1, ($1.count + perLine - 1) / perLine) }
                lines = max(lines, count)
            }
            table.rowHeights[r] = max(CanvasTable.minimumRowHeight, 12 + Double(lines) * 16)
        }
        return table
    }
}
