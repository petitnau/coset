#include "papertext.h"
#include "pdfcheck.h"
#include <QPdfDocument>
#include <cmath>
#ifdef Q_OS_WIN
#include <QBuffer>
#include <QPdfLinkModel>
#else
#include <poppler-link.h>
#include <poppler-qt6.h>
#endif

namespace {
QUrl webLink(const QUrl &url) {
    if (url.isValid() && (url.scheme() == "http" || url.scheme() == "https") && !url.host().isEmpty() &&
        url.userInfo().isEmpty())
        return url;
    return {};
}

bool validSize(const QSizeF &size) {
    return !size.isEmpty() && std::isfinite(size.width()) && std::isfinite(size.height());
}
} // namespace

struct PaperText::Links {
#ifdef Q_OS_WIN
    QPdfLinkModel model;
#else
    std::unique_ptr<Poppler::Document> doc;
#endif
    QMap<int, QList<Link>> pages;
};

PaperText::PaperText(QPdfDocument &pdf, QString file) : pdf(pdf), file(std::move(file)) {}
PaperText::~PaperText() = default;

// Read annotations lazily, once per visited page. Qt 6.4 on Linux
// needs Poppler for this. Only internal destinations and web links
// are navigable. Never invoke a PDF's program, script or file action.
PaperText::Link PaperText::linkAt(const PagePosition &where) {
    if (where.page < 0 || where.page >= pdf.pageCount())
        return {};
    if (!links) {
        links = std::make_unique<Links>();
#ifdef Q_OS_WIN
        links->model.setDocument(&pdf);
#else
        links->doc = Poppler::Document::load(file);
#endif
    }
#ifndef Q_OS_WIN
    if (!links->doc)
        return {};
#endif
    if (!links->pages.contains(where.page)) {
        auto &out = links->pages[where.page];
#ifdef Q_OS_WIN
        auto &model = links->model;
        model.setPage(where.page);
        for (int i = 0; i < model.rowCount({}); ++i) {
            const auto row = model.index(i);
            const auto source = row.data(int(QPdfLinkModel::Role::Link)).value<QPdfLink>();
            Link link;
            link.area = row.data(int(QPdfLinkModel::Role::Rectangle)).toRectF().normalized();
            if (!source.url().isEmpty()) {
                link.url = webLink(source.url());
            } else if (source.page() >= 0 && source.page() < pdf.pageCount()) {
                link.target = source.page();
                if (qIsFinite(source.location().y()))
                    link.height = qBound(0., source.location().y(), pdf.pagePointSize(link.target).height());
            }
            if (link.active())
                out.append(link);
        }
#else
        if (auto page = links->doc->page(where.page)) {
            auto size = pdf.pagePointSize(where.page);
            for (auto &item : page->links()) {
                auto bounds = item->linkArea().normalized();
                Link link;
                link.area = {bounds.x() * size.width(), bounds.y() * size.height(),
                             bounds.width() * size.width(), bounds.height() * size.height()};
                if (auto go = dynamic_cast<Poppler::LinkGoto *>(item.get())) {
                    if (go->isExternal())
                        continue;
                    auto destination = go->destination();
                    if (destination.pageNumber() <= 0 && !destination.destinationName().isEmpty()) {
                        if (auto jump = links->doc->linkDestination(destination.destinationName()))
                            destination = *jump;
                    }
                    link.target = destination.pageNumber() - 1;
                    if (link.target < 0 || link.target >= pdf.pageCount())
                        continue;
                    if (destination.isChangeTop() && qIsFinite(destination.top()))
                        link.height =
                            qBound(0., destination.top(), 1.) * pdf.pagePointSize(link.target).height();
                } else if (auto web = dynamic_cast<Poppler::LinkBrowse *>(item.get())) {
                    link.url = webLink(QUrl(web->url(), QUrl::StrictMode));
                }
                if (link.active())
                    out.append(link);
            }
        }
#endif
    }
    for (const auto &link : std::as_const(links->pages[where.page]))
        if (link.area.contains(where.point))
            return link;
    return {};
}

namespace PdfCheck {
#ifdef Q_OS_WIN
struct Document {
    QBuffer bytes;
    QPdfDocument pdf;
};
#else
using Document = Poppler::Document;
#endif

// Swift owns the bytes throughout the comparison. Each verification
// receives independent documents on its own compilation queue.
void *open(const void *bytes, intptr_t size, int32_t *count) {
    if (!count || !bytes || size <= 0)
        return nullptr;
#ifdef Q_OS_WIN
    auto view = std::make_unique<Document>();
    view->bytes.setData(QByteArray::fromRawData(static_cast<const char *>(bytes), size));
    if (!view->bytes.open(QIODevice::ReadOnly))
        return nullptr;
    view->pdf.load(&view->bytes);
    if (view->pdf.status() != QPdfDocument::Status::Ready || view->pdf.pageCount() <= 0)
        return nullptr;
    *count = view->pdf.pageCount();
    return view.release();
#else
    auto pdf = Document::loadFromData(QByteArray::fromRawData(static_cast<const char *>(bytes), size));
    if (!pdf || pdf->isLocked() || pdf->numPages() <= 0)
        return nullptr;
    *count = pdf->numPages();
    return pdf.release();
#endif
}
int32_t samePage(void *left, void *right, int32_t index) {
    if (!left || !right || index < 0)
        return 0;
#ifdef Q_OS_WIN
    auto &a = static_cast<Document *>(left)->pdf;
    auto &b = static_cast<Document *>(right)->pdf;
    if (index >= a.pageCount() || index >= b.pageCount())
        return 0;
    const auto size = a.pagePointSize(index);
    if (!validSize(size) || size != b.pagePointSize(index) ||
        a.getAllText(index).text() != b.getAllText(index).text())
        return 0;
    const auto rasterSize = (size * qMin(1., 768. / qMax(size.width(), size.height()))).toSize();
    const auto raster = a.render(index, rasterSize);
    return !raster.isNull() && raster == b.render(index, rasterSize);
#else
    auto a = static_cast<Document *>(left)->page(index), b = static_cast<Document *>(right)->page(index);
    if (!a || !b || a->orientation() != b->orientation())
        return 0;
    const auto size = a->pageSizeF();
    if (!validSize(size) || size != b->pageSizeF())
        return 0;
    double dpi = 72. * qMin(1., 768. / qMax(size.width(), size.height()));
    const auto raster = a->renderToImage(dpi, dpi);
    return !raster.isNull() && raster == b->renderToImage(dpi, dpi);
#endif
}
void close(void *p) {
    delete static_cast<Document *>(p);
}

} // namespace PdfCheck
