#include "coset_features.h"
#include "ui.h"
#include "window.h"
#include <QDialog>
#include <QDialogButtonBox>
#include <QFontDatabase>
#include <QHeaderView>
#include <QProgressBar>
#include <QPushButton>
#include <QScrollBar>

using namespace CosetUi;

namespace {
QString summary(const QJsonObject &meta) {
    if (meta.isEmpty())
        return "Typeset the project to see the compiler output.";
    QStringList fields{"pdfLaTeX", meta["master"].toString()};
    if (meta["bibtex"].toBool())
        fields.append("BibTeX");
    int count = meta["passes"].toInt();
    if (count)
        fields.append(count == 1 ? "1 pass" : QString("%1 passes").arg(count));
    int time = meta["duration"].toInt();
    if (meta["accelerated"].toBool())
        fields.append(QString("Preview in %1 ms").arg(time));
    else if (meta["matched"].toBool())
        fields.append(QString("Preview in %1 ms · Verified in %2 ms").arg(meta["elapsed"].toInt()).arg(time));
    else if (time)
        fields.append(QString("%1 ms").arg(time));
    fields.removeAll("");
    return fields.join("  ·  ");
}
} // namespace

QWidget *Window::buildStatus() {
    const auto &ui = Features::workspaceUI();
    auto status = new QWidget;
    status->setFixedSize(56, 30);
    diagnostic = new QToolButton(status);
    diagnostic->setObjectName("buildError");
    diagnostic->setAutoRaise(true);
    diagnostic->setIcon(themed("dialog-error", QStyle::SP_MessageBoxCritical));
    diagnostic->setAccessibleName("Build error");
    diagnostic->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    diagnostic->setFixedSize(status->size());
    diagnostic->setEnabled(false);
    diagnostic->hide();
    connect(diagnostic, &QToolButton::clicked, findChild<QAction *>("log"), &QAction::trigger);

    // Keep an existing problem clickable while the next pass runs.
    auto progress = new QProgressBar(status);
    progress->setObjectName("buildProgress");
    progress->setAccessibleName(ui["typesetting"].toString());
    progress->setToolTip(progress->accessibleName());
    progress->setTextVisible(false);
    progress->setRange(0, 0);
    progress->setGeometry(4, 11, 40, 8);
    progress->hide();
    auto delay = new QTimer(progress);
    delay->setSingleShot(true);
    delay->setTimerType(Qt::PreciseTimer);
    delay->setInterval(ui["buildProgressDelayMS"].toInt());
    connect(delay, &QTimer::timeout, progress, [this, progress] {
        // A retry can still show the last log in the toolbar. Give the
        // empty PDF its own status so it doesn't look like a second failure.
        if (diagnostic->isHidden())
            progress->show();
        preview->buildActivity(progress->accessibleName() + "…");
    });
    connect(&typesetter, &Typesetter::busyChanged, delay, [this, delay, progress](bool building) {
        if (building) {
            delay->start();
        } else {
            delay->stop();
            progress->hide();
            preview->buildActivity({});
        }
    });
    return status;
}

void Window::updateDiagnostics(bool needsTeX) {
    // Missing tools are a setup step. They aren’t an error in the paper.
    const auto meta = needsTeX ? QJsonObject() : typesetter.report();
    const auto items = meta["issues"].toArray();
    const bool error = meta.contains("error");
    const int count = qMax(error ? 1 : 0, int(items.size()));
    const auto text = error             ? meta["error"].toString()
                      : items.isEmpty() ? QString()
                                        : items.first().toObject()["message"].toString();
    diagnostic->setIcon(symbol(error ? "error" : "warning"));
    diagnostic->setText(count > 99 ? "99+" : QString::number(count));
    auto what = error ? (count > 1 ? "errors" : "error") : (count > 1 ? "warnings" : "warning");
    diagnostic->setAccessibleName(QString("Build log, %1 %2").arg(count).arg(what));
    diagnostic->setToolTip(text + "\nShow build log (Ctrl+Shift+L)");
    panelIndicator("issues", 0, 0, error ? count : 0);
    diagnostic->setVisible(count > 0);
    diagnostic->setEnabled(count > 0);
}

void Window::showBuildLog() {
    if (auto log = findChild<QDialog *>("buildLog")) {
        log->showNormal();
        log->raise();
        log->activateWindow();
        return;
    }
    auto dialog = new QDialog(this);
    dialog->setObjectName("buildLog");
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowTitle("Build Log");
    dialog->resize(fittedSize(dialog, {780, 520}));
    auto layout = new QVBoxLayout(dialog);
    layout->setContentsMargins(18, 16, 18, 16);
    layout->setSpacing(12);
    auto info = label("");
    info->setTextFormat(Qt::PlainText);
    info->setWordWrap(true);
    layout->addWidget(info);
    auto problems = tree("buildIssues");
    problems->setObjectName("buildIssues");
    problems->setHeaderLabels({"Source", "Message"});
    problems->setHeaderHidden(false);
    problems->setRootIsDecorated(false);
    problems->header()->resizeSection(0, 200);
    problems->setMaximumHeight(155);
    problems->setAccessibleName("Typesetting problems");
    layout->addWidget(problems);
    auto log = new QPlainTextEdit(dialog);
    log->setObjectName("compilerOutput");
    log->setReadOnly(true);
    log->setLineWrapMode(QPlainTextEdit::NoWrap);
    log->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
    layout->addWidget(log, 1);
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    auto build = buttons->addButton("Typeset from Scratch", QDialogButtonBox::ActionRole);
    connect(build, &QPushButton::clicked, buildAction, &QAction::trigger);
    build->setEnabled(buildAction->isEnabled());
    connect(buildAction, &QAction::enabledChanged, build, &QPushButton::setEnabled);
    connect(buttons, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    layout->addWidget(buttons);
    auto refresh = [this, info, problems, log] {
        const auto meta = typesetter.report();
        info->setText(summary(meta));
        problems->clear();
        for (auto entry : meta["issues"].toArray()) {
            const auto issue = entry.toObject();
            const auto path = issue["path"].toString(), message = issue["message"].toString();
            const int line = issue["line"].toInt(1);
            auto row = new QTreeWidgetItem(problems, {path + " · " + QString::number(line), message});
            row->setToolTip(0, path);
            row->setToolTip(1, message.toHtmlEscaped());
            row->setData(0, Qt::UserRole, path);
            row->setData(1, Qt::UserRole, line);
        }
        problems->setVisible(problems->topLevelItemCount() > 0);
        auto output = typesetter.lastLog();
        if (output != log->toPlainText()) {
            const bool follow = log->verticalScrollBar()->value() == log->verticalScrollBar()->maximum();
            log->setPlainText(output);
            if (follow)
                log->moveCursor(QTextCursor::End);
        }
    };
    connect(&typesetter, &Typesetter::verified, dialog, refresh);
    connect(&typesetter, &Typesetter::completed, dialog, refresh);
    connect(&typesetter, &Typesetter::failed, dialog, refresh);
    connect(problems, &QTreeWidget::itemActivated, dialog, [this, dialog](QTreeWidgetItem *row) {
        const auto path = row->data(0, Qt::UserRole).toString();
        int line = row->data(1, Qt::UserRole).toInt();
        for (const auto &file : project.files()) {
            if (file.path != path || !file.source())
                continue;
            dialog->accept();
            remember();
            showSource();
            openFile(file.id);
            editor->jump(line, .32);
            editor->setFocus();
            return;
        }
    });
    refresh();
    dialog->show();
}
