#include "print.h"
#include <QMessageBox>
#include <QPainter>
#include <QPdfDocument>
#include <QPrinter>
#include <QPushButton>

PrintDestination printDestination(QWidget *owner, const QStringList &printers) {
    if (!printers.isEmpty())
        return PrintDestination::Printer;
    // The Windows print dialog can return Cancel immediately on a new PC
    // with no print queues. Offer the normal PDF export before typesetting.
    QMessageBox dialog(QMessageBox::Information, "Print", "No printers found.", QMessageBox::Cancel, owner);
    dialog.setInformativeText("Add a printer in Windows Settings or save a PDF.");
    auto save = dialog.addButton("Export PDF…", QMessageBox::AcceptRole);
    dialog.setDefaultButton(save);
    dialog.exec();
    return dialog.clickedButton() == save ? PrintDestination::Export : PrintDestination::Cancel;
}

bool printPages(QPdfDocument &pdf, QPrinter &printer) {
    if (pdf.status() != QPdfDocument::Status::Ready || !pdf.pageCount())
        return false;
    const auto ranges = printer.pageRanges();
    const auto selected = printer.printRange() == QPrinter::PageRange;
    if (selected && (ranges.isEmpty() || ranges.firstPage() > pdf.pageCount()))
        return false;

    QPainter painter;
    if (!painter.begin(&printer))
        return false;
    const auto reverse = printer.pageOrder() == QPrinter::LastPageFirst;
    bool started = false;
    for (int i = 0; i < pdf.pageCount(); ++i) {
        const int page = reverse ? pdf.pageCount() - i - 1 : i;
        if (selected && !ranges.contains(page + 1))
            continue;
        const QSize paper(printer.width(), printer.height());
        auto size = pdf.pagePointSize(page);
        if (!size.isValid() || size.isEmpty() || !qIsFinite(size.width()) || !qIsFinite(size.height())) {
            printer.abort();
            return false;
        }
        // Keep only one raster in memory, even on a 1200 dpi printer.
        size.scale(paper, Qt::KeepAspectRatio);
        auto pixels = size.toSize();
        if (pixels.width() > 4096 || pixels.height() > 4096)
            pixels.scale(4096, 4096, Qt::KeepAspectRatio);
        const auto image = pdf.render(page, pixels, {}, QImage::Format_RGB32, Qt::white);
        if (image.isNull() || (started && !printer.newPage())) {
            printer.abort();
            return false;
        }
        QRectF target(QPointF(0, 0), size);
        target.moveCenter(QPointF(paper.width() / 2., paper.height() / 2.));
        painter.drawImage(target, image);
        started = true;
    }
    return painter.end() && started && printer.printerState() != QPrinter::Error;
}
