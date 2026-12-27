#pragma once
#include <QByteArray>
#include <QList>

// A small PDF with an internal link, a web URL, inert local-file action
// and invisible text for comparison. Font availability varies between Qt
// platforms, so use a standard PDF font instead of the host font database.
inline QByteArray samplePDF(bool changed = false, bool hiddenEdit = false, int pages = 2) {
    Q_ASSERT(pages >= 2);
    QByteArray children = "3 0 R 4 0 R";
    for (int i = 2; i < pages; ++i)
        children += " " + QByteArray::number(9 + i) + " 0 R";
    auto stream = [](QByteArray color, QByteArray extra = {}) {
        const auto content = color + " rg 0 0 300 400 re f\n" + extra;
        return "<< /Length " + QByteArray::number(content.size()) + " >>\nstream\n" + content + "endstream";
    };
    QList<QByteArray> objects{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [" + children + "] /Count " + QByteArray::number(pages) +
            " /MediaBox [0 0 300 400] >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 10 0 R >> >> /Contents 5 0 R /Annots [7 0 R "
        "8 0 R 9 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 10 0 R >> >> /Contents 6 0 R >>",
        stream("1 0 0", "BT /F1 14 Tf 1 1 1 rg 20 360 Td (Introduction) Tj ET\n"),
        stream(changed ? "0 1 0" : "0 0 1", hiddenEdit ? "BT /F1 14 Tf 3 Tr 20 80 Td (Edited) Tj ET\n"
                                                       : "BT /F1 14 Tf 3 Tr 20 80 Td (Initial) Tj ET\n"),
        "<< /Type /Annot /Subtype /Link /Rect [10 300 110 340] /Dest [4 0 R /XYZ 0 300 null] >>",
        "<< /Type /Annot /Subtype /Link /Rect [10 200 110 240] /A << /S /URI /URI (https://example.invalid/) "
        ">> >>",
        "<< /Type /Annot /Subtype /Link /Rect [10 100 110 140] /A << /S /URI /URI (file:///C:/test.tex) >> "
        ">>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"};
    const auto continuation = objects.at(3);
    for (int i = 2; i < pages; ++i)
        objects.append(continuation);
    QByteArray pdf = "%PDF-1.6\n";
    QByteArray entries = "0000000000 65535 f \n";
    for (int i = 0; i < objects.size(); ++i) {
        entries += QByteArray::number(pdf.size()).rightJustified(10, '0') + " 00000 n \n";
        pdf += QByteArray::number(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
    }
    const auto offset = QByteArray::number(pdf.size());
    const auto size = QByteArray::number(objects.size() + 1);
    return pdf + "xref\n0 " + size + "\n" + entries + "trailer\n<< /Size " + size +
           " /Root 1 0 R >>\nstartxref\n" + offset + "\n%%EOF\n";
}
