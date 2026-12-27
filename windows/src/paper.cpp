#include "paper.h"
#include "ui.h"
#include <QPdfPageNavigator>
#include <QTextDocument>

using namespace CosetUi;

Paper::Paper() {
    setMinimumWidth(255);
    auto body = stack(this);
    auto row = paneHeader(body);
    title = pathLabel();
    title->setText("PDF");
    title->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    row->addWidget(title, 1);
    previous = tool(symbol("up"), "Previous Page");
    next = tool(symbol("down"), "Next Page");
    position = label({});
    auto fit = tool(symbol("fit"), "Switch between fit page and fit width");
    refresh = tool(symbol("refresh"), "Reload PDF from disk");
    previous->setObjectName("previousPage");
    next->setObjectName("nextPage");
    fit->setObjectName("fitPDF");
    refresh->setObjectName("reloadPDF");
    refresh->setEnabled(false);
    row->addWidget(previous);
    row->addWidget(position);
    row->addWidget(next);
    row->addWidget(fit);
    row->addWidget(refresh);
    message = label("Select a PDF in Files to view it here.");
    message->setObjectName("pdfMessage");
    message->setAlignment(Qt::AlignCenter);
    message->setWordWrap(true);
    message->setMargin(18);
    body->addWidget(message, 1);
    view = new QPdfView;
    view->setObjectName("preview");
    view->setAccessibleName("PDF preview");
    view->setPageMode(QPdfView::PageMode::MultiPage);
    view->setZoomMode(QPdfView::ZoomMode::FitToWidth);
    view->setFrameShape(QFrame::NoFrame);
    pdf = new QPdfDocument(view);
    data = new QBuffer(pdf);
    view->setDocument(pdf);
    body->addWidget(view, 1);
    view->hide();
    auto pages = view->pageNavigator();
    connect(previous, &QToolButton::clicked, this, [pages] { pages->jump(pages->currentPage() - 1, {}); });
    connect(next, &QToolButton::clicked, this, [pages] { pages->jump(pages->currentPage() + 1, {}); });
    connect(fit, &QToolButton::clicked, this, [this] {
        using Zoom = QPdfView::ZoomMode;
        view->setZoomMode(view->zoomMode() == Zoom::FitToWidth ? Zoom::FitInView : Zoom::FitToWidth);
    });
    connect(refresh, &QToolButton::clicked, this, &Paper::reload);
    connect(pages, &QPdfPageNavigator::currentPageChanged, this, &Paper::updatePages);
    connect(pdf, &QPdfDocument::statusChanged, this, [this, fit](QPdfDocument::Status status) {
        const bool ready = status == QPdfDocument::Status::Ready && pdf->pageCount() > 0;
        if (status == QPdfDocument::Status::Error || (status == QPdfDocument::Status::Ready && !ready))
            message->setText("Couldn’t open this PDF. Check the file and reload it.");
        view->setVisible(ready);
        message->setVisible(!ready);
        fit->setEnabled(ready);
        if (ready) {
            view->setZoomMode(zoomMode);
            if (zoomMode == QPdfView::ZoomMode::Custom)
                view->setZoomFactor(zoomFactor);
            view->pageNavigator()->jump(qBound(0, resumePage, pdf->pageCount() - 1), {});
        }
        updatePages();
    });
    fit->setEnabled(false);
    updatePages();
}

Paper::~Paper() {
    // Closing a loaded document emits statusChanged. Let the view handle
    // that while its viewport still exists, before Qt tears down its children.
    pdf->disconnect(this);
    pdf->close();
}

void Paper::updatePages() {
    const int page = view->pageNavigator()->currentPage() + 1;
    const int count = pdf->status() == QPdfDocument::Status::Ready ? pdf->pageCount() : 0;
    previous->setEnabled(count && page > 1);
    next->setEnabled(count && page < count);
    position->setText(count ? QString("%1 / %2").arg(page).arg(count) : QString());
}

void Paper::display(const QString &path, const QByteArray &bytes, const QString &error) {
    // Closing resets the navigator before a replacement is ready. Keep the
    // last good page across a failed reload, but never across different files.
    if (path != current)
        resumePage = 0;
    else if (pdf->status() == QPdfDocument::Status::Ready)
        resumePage = view->pageNavigator()->currentPage();
    zoomMode = view->zoomMode();
    zoomFactor = view->zoomFactor();
    pdf->close();
    data->close();
    data->setData(bytes);
    current = path;
    title->setText(path);
    title->setToolTip(Qt::convertFromPlainText(path));
    refresh->setEnabled(true);
    if (!error.isEmpty() || bytes.isEmpty()) {
        message->setText(error.isEmpty() ? "This PDF is empty." : error);
        return;
    }
    message->setText("Opening PDF…");
    data->open(QIODevice::ReadOnly);
    pdf->load(data);
}
