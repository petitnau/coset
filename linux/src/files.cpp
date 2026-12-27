#include "files.h"
#include "coset_features.h"
#include "desktop.h"
#include "fileio.h"
#include "history.h"
#include "reading.h"
#include "settings.h"
#include "ui.h"
#include "window.h"
#include <QAction>
#include <QCheckBox>
#include <QComboBox>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QFutureWatcher>
#include <QInputDialog>
#include <QMenu>
#include <QMessageBox>
#include <QMouseEvent>
#include <QPushButton>
#include <QtConcurrent/QtConcurrentRun>
using namespace CosetUi;

namespace {
bool isTeX(const QString &name) {
    return name.endsWith(".tex", Qt::CaseInsensitive) || name.endsWith(".ltx", Qt::CaseInsensitive);
}
// A chooser returns a name. Pin and bound the read, including the case
// where a file gets replaced between choosing the path and opening it.
QJsonObject selectedFile(const QString &path) {
    const auto name = QFileInfo(path).fileName();
    QJsonObject failure{{"error", "Choose a regular file up to 4 MiB for source or 24 MiB for figures."}};
    auto bytes = FileIO::selected(path);
    if (!bytes)
        return failure;
    return {{"op", "addSelected"},
            {"path", name},
            {"data", QString::fromLatin1(
                         bytes->toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals))}};
}
} // namespace
ProjectFiles::ProjectFiles(Window *window) : QObject(window), w(window), tree(w->files) {
    auto menu = w->findChild<QMenu *>("fileMenu");
    auto before = menu->findChild<QAction *>("afterNewProject");
    if (!before)
        before = menu->findChild<QAction *>("openFolder");
    newFile = new QAction("New File…", this);
    newFile->setObjectName("newFile");
    newFile->setShortcut(QKeySequence("Ctrl+Alt+N"));
    connect(newFile, &QAction::triggered, this, [this] { suggestName(); });
    include = new QAction("Add Files…", this);
    include->setObjectName("addFiles");
    connect(include, &QAction::triggered, this, &ProjectFiles::choose);
    menu->insertAction(before, newFile);
    menu->insertAction(before, include);
    auto projectMenu = w->findChild<QMenu *>("projectMenu");
    auto beforeProject = projectMenu->actions().value(0);
    settings = new QAction("Project Settings…", this);
    connect(settings, &QAction::triggered, this, &ProjectFiles::preferences);
    projectMenu->insertAction(beforeProject, settings);
    auto open = new QAction("Show Project Folder", this);
    connect(open, &QAction::triggered, this, [this] { reveal(); });
    projectMenu->insertAction(beforeProject, open);
    projectMenu->insertSeparator(beforeProject);
    settings->setObjectName("projectSettings");
    automaticToggle = w->findChild<QMenu *>("buildMenu")->addAction("Typeset Automatically");
    automaticToggle->setCheckable(true);
    automaticToggle->setChecked(true);
    automaticToggle->setObjectName("automaticTypeset");
    connect(automaticToggle, &QAction::triggered, this, &ProjectFiles::setAutomatic);
    add = tool(symbol("plus"), {});
    add->setObjectName("addFilesButton");
    add->setPopupMode(QToolButton::InstantPopup);
    auto popup = new QMenu(add);
    popup->addAction(newFile);
    popup->addAction(include);
    popup->addSeparator();
    popup->addAction(open);
    add->setMenu(popup);
    w->fileTools->addStretch();
    const auto tools = Features::workspaceUI()["sidebar"].toObject()["fileTools"].toArray();
    for (const auto &value : tools) {
        const auto item = value.toObject();
        const auto key = item["id"].toString(), title = item["title"].toString();
        if (key == "add") {
            add->setToolTip(title);
            add->setAccessibleName(title);
            w->fileTools->addWidget(add);
        } else if (key == "settings") {
            auto setup = tool(symbol("settings"), title);
            connect(setup, &QToolButton::clicked, this, &ProjectFiles::preferences);
            w->fileTools->addWidget(setup);
        } else if (key == "history") {
            auto history = tool(symbol("history"), title + " (Ctrl+Shift+H)");
            connect(history, &QToolButton::clicked, this,
                    [this] { w->versions->open(HistoryDialog::Timeline); });
            w->fileTools->addWidget(history);
        }
    }
    tree->setContextMenuPolicy(Qt::CustomContextMenu);
    tree->viewport()->installEventFilter(this);
    connect(tree, &QTreeWidget::customContextMenuRequested, this, &ProjectFiles::menu);
    connect(this, &ProjectFiles::issue, w, &Window::feedback);
    connect(&w->project, &Project::stateChanged, this, &ProjectFiles::buttons);
    connect(&w->project, &Project::connected, this, [this] {
        setAutomatic(Settings().value(scope() + "/automatic", true).toBool());
        buttons();
    });
    connect(&w->project, &Project::branchChanging, this, [this] { pending.clear(); });
    buttons();
}
bool ProjectFiles::eventFilter(QObject *target, QEvent *event) {
    if (target == tree->viewport() && event->type() == QEvent::MouseButtonPress) {
        if (static_cast<QMouseEvent *>(event)->button() == Qt::RightButton)
            return true;
    }
    return QObject::eventFilter(target, event);
}
bool ProjectFiles::ready() const {
    return w->project.canEdit() && !w->project.reviewer() && !w->project.exporting() && !loading;
}
QString ProjectFiles::scope() const {
    return Settings::project(w->project.storage());
}
void ProjectFiles::setAutomatic(bool value) {
    live = value;
    automaticToggle->setChecked(value);
    if (!w->project.storage().isEmpty())
        Settings().setValue(scope() + "/automatic", value);
    if (!value) {
        w->debounce.stop();
        w->preview->discardPages();
        w->typesetter.anticipate({}, 0);
    } else if (w->stale && w->project.hasAssets())
        w->debounce.start(40);
}
void ProjectFiles::buttons() {
    include->setEnabled(ready());
    newFile->setEnabled(ready());
    add->setEnabled(ready());
    settings->setEnabled(w->project.ready());
    automaticToggle->setEnabled(w->project.ready());
}
QJsonObject ProjectFiles::run(QJsonObject request) {
    if (!ready()) {
        emit issue("Project editing is paused.");
        return {};
    }
    const auto value = w->project.apply(request);
    if (value.contains("error")) {
        emit issue(value["error"].toString());
        return {};
    }
    return value;
}
QString ProjectFiles::create(QString path, QString text) {
    auto value = run({{"op", "create"}, {"path", path.trimmed()}, {"text", text}});
    auto id = value.value("id").toString();
    if (!id.isEmpty())
        w->openFile(id);
    return id;
}
bool ProjectFiles::rename(QString id, QString path) {
    if (!w->project.file(id))
        return false;
    return !run({{"op", "rename"}, {"id", id}, {"path", path.trimmed()}}).isEmpty();
}
bool ProjectFiles::setMain(QString id, bool bibliography) {
    auto file = w->project.file(id);
    if (!file || !file->source() || !isTeX(file->path))
        return false;
    if (run({{"op", "setBuildSettings"}, {"id", id}, {"bibliography", bibliography}}).isEmpty())
        return false;
    w->typeset(true);
    return true;
}
bool ProjectFiles::remove(QString id) {
    auto file = w->project.file(id);
    if (!file || !ready())
        return false;
    const auto name = file->path;
    const auto stamp = w->project.currentRevision(id);
    const auto origin = w->project.draft();
    if (stamp.isEmpty())
        return false;
    auto question = w->project.access().value("mode") == "project"
                        ? "Remove " + name + " from this branch for everyone?"
                        : "Remove " + name + " from this branch?";
    QMessageBox box(QMessageBox::Warning, "Remove File", {}, QMessageBox::Cancel, w);
    box.setTextFormat(Qt::PlainText);
    box.setText(question);
    auto confirm = box.addButton("Remove", QMessageBox::DestructiveRole);
    confirm->setObjectName("confirmDelete");
    box.setDefaultButton(QMessageBox::Cancel);
    box.exec();
    if (box.clickedButton() != confirm)
        return false;
    if (origin != w->project.draft() || stamp != w->project.currentRevision(id)) {
        emit issue("The file changed. Review it before removing it.");
        return false;
    }
    return !run({{"op", "delete"}, {"id", id}}).isEmpty();
}
void ProjectFiles::suggestName(QString id, QString folder) {
    auto f = w->project.file(id);
    const auto branch = w->project.draft(), previous = f ? f->path : QString();
    if (!id.isEmpty() && !f)
        return;
    QInputDialog d(w);
    d.setWindowTitle(f ? "Rename File" : "New File");
    d.setLabelText("Path in project");
    d.setTextValue(f ? previous : folder + "untitled.tex");
    d.setOkButtonText(f ? "Rename" : "Create");
    d.setMinimumWidth(420);
    if (auto line = d.findChild<QLineEdit *>()) {
        auto path = QFileInfo(d.textValue());
        line->setSelection(d.textValue().lastIndexOf('/') + 1, path.completeBaseName().size());
    }
    if (d.exec() != QDialog::Accepted || d.textValue().trimmed().isEmpty())
        return;
    if (branch != w->project.draft())
        return;
    if (id.isEmpty())
        create(d.textValue());
    else if (auto current = w->project.file(id); current && current->path == previous)
        rename(id, d.textValue());
    else
        emit issue("The filename changed. Reopen Rename File.");
}
void ProjectFiles::menu(QPoint point) {
    auto node = tree->itemAt(point);
    QMenu menu(w);
    auto id = node ? node->data(0, Qt::UserRole).toString() : QString();
    auto file = w->project.file(id);
    if (!file) {
        const auto folder = node ? node->data(0, Qt::UserRole + 1).toString() : QString();
        menu.addAction(folder.isEmpty() ? "New File…" : "New File in Folder…", this,
                       [this, folder] { suggestName({}, folder); })
            ->setEnabled(ready());
        menu.addAction("Open Folder", this, [this, folder] { reveal(folder); });
        if (folder.isEmpty())
            menu.addAction(include);
    } else {
        const auto branch = w->project.draft(), path = file->path;
        const auto spec = Features::call({{"feature", "sidebarFileMenu"},
                                          {"id", id},
                                          {"path", path},
                                          {"blob", file->hash},
                                          {"master", w->project.mainId()},
                                          {"reviewer", w->project.reviewer()},
                                          {"editable", ready()},
                                          {"available", w->project.ready() && !w->project.changingBranch()}});
        for (const auto &value : spec["items"].toArray()) {
            const auto item = value.toObject();
            const auto action = item["id"].toString();
            if (item["separator"].toBool())
                menu.addSeparator();
            auto command = menu.addAction(item["title"].toString(), this, [this, id, action, branch, path] {
                const auto current = w->project.file(id);
                if (!current || current->path != path || branch != w->project.draft())
                    return;
                if (action == "open")
                    w->openFile(id);
                else if (action == "history")
                    w->versions->open(HistoryDialog::FileVersions, id);
                else if (action == "reveal")
                    reveal(QFileInfo(path).path());
                else if (action == "main" && ready())
                    setMain(id, w->project.buildOptions().value("bibliography").toBool(true));
                else if (action == "rename" && ready())
                    suggestName(id);
                else if (action == "delete" && ready())
                    remove(id);
            });
            command->setEnabled(item["enabled"].toBool());
            command->setData(action);
        }
    }
    menu.exec(tree->viewport()->mapToGlobal(point));
}
void ProjectFiles::reveal(QString path) {
    auto root = w->project.folder();
    auto dir = QFileInfo(QDir(root).filePath(path)).canonicalFilePath();
    if (root.isEmpty() || dir.isEmpty() || !Desktop::insideProject(dir, root) || !QFileInfo(dir).isDir() ||
        !QDesktopServices::openUrl(QUrl::fromLocalFile(dir)))
        emit issue("This folder is unavailable.");
}
void ProjectFiles::choose() {
    if (!ready())
        return;
    auto paths = QFileDialog::getOpenFileNames(w, "Add Files", QFileInfo(w->project.folder()).path(), {},
                                               nullptr, QFileDialog::DontResolveSymlinks);
    if (!paths.isEmpty())
        importFiles(paths);
}
void ProjectFiles::importFiles(const QStringList &paths) {
    if (!ready() || paths.isEmpty())
        return;
    loading = true;
    branch = w->project.draft();
    for (const auto &path : paths)
        pending.enqueue(path);
    buttons();
    readNext();
}
void ProjectFiles::readNext() {
    if (pending.isEmpty() || !w->project.canEdit() || w->project.draft() != branch || w->project.reviewer()) {
        pending.clear();
        loading = false;
        buttons();
        emit finished();
        return;
    }
    const auto path = pending.dequeue();
    auto watcher = new QFutureWatcher<QJsonObject>(this);
    connect(watcher, &QFutureWatcher<QJsonObject>::finished, this, [this, watcher] {
        const auto packet = watcher->result();
        watcher->deleteLater();
        if (!w->project.canEdit() || w->project.draft() != branch || w->project.reviewer()) {
            readNext();
            return;
        }
        if (packet.contains("error")) {
            pending.clear();
            emit issue(packet["error"].toString());
            readNext();
            return;
        }
        w->project.request(packet, this, [this, name = packet["path"].toString()](const QJsonObject &r) {
            if (r.contains("error")) {
                pending.clear();
                emit issue(name + "   ·   " + r["error"].toString());
            } else
                emit imported(name);
            readNext();
        });
    });
    watcher->setFuture(QtConcurrent::run([path] { return selectedFile(path); }));
}
void ProjectFiles::preferences() {
    if (!w->project.ready())
        return;
    QDialog d(w);
    d.setObjectName("projectSettings");
    d.setWindowTitle("Project Settings");
    d.setMinimumWidth(420);
    auto layout = new QVBoxLayout(&d);
    auto heading = label(QFileInfo(w->project.folder()).fileName(), true);
    layout->addWidget(heading);
    auto form = new QFormLayout;
    auto master = new QComboBox;
    master->setObjectName("mainDocument");
    const auto initial = w->project.mainId();
    const auto original = w->project.buildOptions();
    const auto origin = w->project.draft();
    for (const auto &f : w->project.files())
        if (f.source() && isTeX(f.path))
            master->addItem(f.path, f.id);
    master->setCurrentIndex(master->findData(initial));
    master->setEnabled(ready() && master->count());
    form->addRow("Main document", master);
    auto bib = new QCheckBox("Run BibTeX automatically");
    bib->setObjectName("automaticBibliography");
    bib->setChecked(original.value("bibliography").toBool(true));
    bib->setEnabled(master->isEnabled());
    form->addRow(QString(), bib);
    layout->addLayout(form);
    layout->addSpacing(8);
    layout->addWidget(label("On this computer", true));
    auto typeset = new QCheckBox("Typeset automatically");
    typeset->setChecked(live);
    layout->addWidget(typeset);
    auto link = new QCheckBox(Features::workspaceUI()["reading"].toObject()["linkSetting"].toString());
    link->setChecked(w->reading->linked());
    layout->addWidget(link);
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Save | QDialogButtonBox::Cancel);
    buttons->addButton("Show Recovered Files", QDialogButtonBox::ActionRole);
    connect(buttons, &QDialogButtonBox::clicked, &d, [this, buttons](QAbstractButton *b) {
        if (buttons->buttonRole(b) == QDialogButtonBox::ActionRole)
            w->versions->recovered();
    });
    connect(buttons, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    layout->addWidget(buttons);
    if (d.exec() != QDialog::Accepted || origin != w->project.draft())
        return;
    const auto choice = master->currentData().toString();
    if (master->isEnabled() && !choice.isEmpty() &&
        (choice != initial || bib->isChecked() != original.value("bibliography").toBool(true))) {
        if (w->project.buildOptions() != original || initial != w->project.mainId()) {
            emit issue("The project settings changed. Open them again to review.");
            return;
        }
        if (!setMain(choice, bib->isChecked()))
            return;
    }
    setAutomatic(typeset->isChecked());
    w->reading->setLinked(link->isChecked());
}
