#include "Window.h"
#include "../Native/Identity.hpp"
#ifdef DISKLENS_PDF
#include <QPdfDocument>
#endif
#ifdef DISKLENS_DBUS
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#endif
#ifdef Q_OS_WIN
#include <shobjidl.h>
#endif

namespace {
#ifdef Q_OS_WIN
const QString trashLabel = "Move to Recycle Bin";
#else
const QString trashLabel = "Move to Trash";
#endif

bool inspect(const QString &path, DLInfo &info) {
    return dl_inspect(path.toUtf8().constData(), &info) && !info.symlink && !info.skipped;
}
bool same(const QString &path, const QString &key) {
    DLInfo info{};
    return !key.isEmpty() && inspect(path, info) && key == identity(info);
}
bool inside(QString path, QString parent) {
    if (parent.isEmpty()) return false;
    if (!parent.endsWith('/')) parent += '/';
#ifdef Q_OS_WIN
    return path.startsWith(parent, Qt::CaseInsensitive);
#else
    return path.startsWith(parent);
#endif
}

// Roots and protected system locations must stay intact even for an elevated process.
bool protectedPath(const QString &path) {
    QFileInfo f(path);
    const auto home = QDir::homePath();
    if (f.isRoot() || path == home || inside(home, path) || !f.isWritable() || !f.dir().isReadable() ||
        !QFileInfo(f.absolutePath()).isWritable())
        return true;
    for (auto role :
         {QStandardPaths::DesktopLocation, QStandardPaths::DocumentsLocation,
          QStandardPaths::DownloadLocation, QStandardPaths::MusicLocation, QStandardPaths::PicturesLocation,
          QStandardPaths::MoviesLocation, QStandardPaths::GenericDataLocation,
          QStandardPaths::GenericConfigLocation, QStandardPaths::GenericCacheLocation})
        if (path == QStandardPaths::writableLocation(role)) return true;
#ifdef Q_OS_WIN
    for (const auto *key : {"SystemRoot", "ProgramFiles", "ProgramFiles(x86)", "ProgramData", "APPDATA",
                            "LOCALAPPDATA", "OneDrive", "OneDriveCommercial"}) {
        auto base = QDir::fromNativeSeparators(qEnvironmentVariable(key));
        if (base.isEmpty()) continue;
        if (path.compare(base, Qt::CaseInsensitive) == 0 || inside(base, path)) return true;
        if (inside(path, base) && !QString(key).contains("APPDATA")) return true;
    }
    if (path.contains("/$Recycle.Bin/", Qt::CaseInsensitive) ||
        path.endsWith("/$Recycle.Bin", Qt::CaseInsensitive))
        return true;
#else
    for (const QString &base : QStringList{"/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc",
                                           "/sbin", "/sys", "/usr", "/var", "/run", "/opt", "/root", "/snap"})
        if (path == base || inside(path, base)) return true;
    if (path == "/tmp" || path == "/home" || path == "/media" || path == "/mnt") return true;
#endif
    if (path.contains("/.Trash") || path.contains("/.local/share/Trash")) return true;
    for (const QString dir : {"OneDrive", "Dropbox", "Google Drive", "iCloudDrive"})
        if (path == home + "/" + dir) return true;
    return false;
}

// Recursively plan a permanent removal without following links or crossing a
// mount boundary. Only the entries inspected here may be removed, in postorder.
struct Entry {
    QString path, key;
    bool folder;
};
bool collect(const QString &path, const DLInfo &parent, QList<Entry> &entries, int depth = 0) {
    if (depth > 256 || entries.size() >= 100000 || protectedPath(path)) return false;
    if (parent.directory) {
        DLInfo here{};
        auto *cursor = dl_open(path.toUtf8().constData(), &here);
        if (!cursor) return false;
        std::unique_ptr<DLDirectory, decltype(&dl_close)> owner(cursor, &dl_close);
        if (identity(here) != identity(parent)) return false;
        for (;;) {
            DLInfo child{};
            const char *name = nullptr;
            int result = dl_next(cursor, &child, &name);
            if (!result) break;
            if (result != 1 || !name || child.skipped || child.symlink || child.device != here.device ||
                child.mount_id != here.mount_id)
                return false;
            auto text = QString::fromUtf8(name);
            if (text.toUtf8() != name || !collect(path + "/" + text, child, entries, depth + 1)) return false;
        }
    }
    entries.append({path, identity(parent), bool(parent.directory)});
    return true;
}

class ConfirmRemoval final : public QDialog {
  public:
    using QDialog::QDialog;
    void keyPressEvent(QKeyEvent *event) override {
        if (event->key() != Qt::Key_Return && event->key() != Qt::Key_Enter) QDialog::keyPressEvent(event);
    }
};
} // namespace

QList<Row> Window::selection() const {
    QList<Row> items;
    if (scanning || model.nodes.isEmpty()) return items;
    if (tree->hasFocus()) {
        for (const auto &i : tree->selectionModel()->selectedRows())
            items.append(folderRow(Outline::id(i)));
    } else if (views->currentWidget() == table) {
        for (const auto &i : table->selectionModel()->selectedRows())
            items.append(listing.rows[proxy.mapToSource(i).row()]);
    }
    return items;
}
void Window::reveal(const Row &row) {
#ifdef Q_OS_WIN
    QProcess::startDetached("explorer.exe", {"/select,", native(row.path)});
#else
    auto parent = QUrl::fromLocalFile(QFileInfo(row.path).absolutePath());
#ifdef DISKLENS_DBUS
    auto message =
        QDBusMessage::createMethodCall("org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
                                       "org.freedesktop.FileManager1", "ShowItems");
    message << QStringList{QUrl::fromLocalFile(row.path).toString(QUrl::FullyEncoded)} << QString();
    auto *call = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(message, 3000), this);
    connect(call, &QDBusPendingCallWatcher::finished, this, [parent](QDBusPendingCallWatcher *done) {
        if (done->isError()) QDesktopServices::openUrl(parent);
        done->deleteLater();
    });
#else
    QDesktopServices::openUrl(parent);
#endif
#endif
}

void Window::context(QList<Row> items, QPoint pos) {
    if (items.isEmpty()) return;
    auto r = items.first();
    QMenu m(this);
    if (items.size() == 1 && r.id != -1)
        m.addAction("Show Contents", this, [this, r] {
            tabs->setCurrentIndex(Details);
            enter(r.id);
        });
    if (items.size() == 1 && !r.key.isEmpty()) {
        m.addAction("Reveal in File Manager", this, [this, r] { reveal(r); });
        m.addAction("Open", this, [r] {
            if (same(r.path, r.key)) QDesktopServices::openUrl(QUrl::fromLocalFile(r.path));
        });
        m.addAction("Quick Look", this, [this, r] { preview(r); });
    }
    if (!r.path.isEmpty())
        m.addAction("Copy Path", this, [items] {
            QStringList paths;
            for (const auto &i : items)
                paths << native(i.path);
            QApplication::clipboard()->setText(paths.join('\n'));
        });
    if (r.id >= 0 && tree->hasFocus()) {
        m.addAction("Expand All Below", this, [this, r] { tree->expandRecursively(model.item(r.id), 6); });
        m.addAction("Collapse", this, [this, r] { tree->collapse(model.item(r.id)); });
    }
    if (!incomplete && !replacement && !r.key.isEmpty() && r.id != 0 && r.id >= -1) {
        m.addSeparator();
        m.addAction(trashLabel + "…", this, [this, items] { removeItems(items, false); });
        m.addAction("Delete Immediately…", this, [this, items] { removeItems(items, true); });
    }
    if (!replacement && !trashHistory.isEmpty()) m.addAction("Undo " + trashLabel, this, &Window::undo);
    if (!m.isEmpty()) m.exec(pos);
}
void Window::removeItems(QList<Row> items, bool permanent) {
    if (incomplete || scanning || replacement || items.isEmpty() || model.nodes.isEmpty()) return;
    auto refuse = [this](const QString &path) {
        QMessageBox::warning(this, "Cannot remove item",
                             "The selection includes a protected, linked, inaccessible or changed item. "
                             "Rescan and review the selection.\n\n" +
                                 native(path));
    };
    DLInfo root{};
    if (!inspect(rootPath, root) || identity(root) != model.nodes.first().key) {
        refuse(rootPath);
        return;
    }
    qint64 bytes = 0;
    QStringList paths;
    QList<Entry> plan;
    for (const auto &item : items) {
        DLInfo info{};
        if (item.id >= model.nodes.size() || item.id == 0 || item.id < -1 || item.parent < 0 ||
            item.parent >= model.nodes.size() ||
            !same(QFileInfo(item.path).absolutePath(), model.nodes[item.parent].key) ||
            !inside(item.path, rootPath) || protectedPath(item.path) || !inspect(item.path, info) ||
            identity(info) != item.key || info.device != root.device || info.mount_id != root.mount_id ||
            (item.id >= 0 && model.nodes[item.id].unreadable) ||
            (permanent && !collect(item.path, info, plan))) {
            refuse(item.path);
            return;
        }
        for (const auto &p : std::as_const(paths))
            if (inside(item.path, p) || inside(p, item.path) || p == item.path) {
                refuse(item.path);
                return;
            }
        paths << item.path;
        bytes += item.allocated;
    }
    ConfirmRemoval question(this);
    question.setWindowTitle(permanent ? "Delete Immediately" : trashLabel);
    QVBoxLayout l(&question);
    auto *caption = new QLabel;
    caption->setTextFormat(Qt::PlainText);
    caption->setText(QString("%1 %2 (%3 on disk)?")
                         .arg(permanent ? "Permanently delete" : "Move",
                              items.size() == 1 ? items.first().name : countText(items.size()) + " items",
                              pref.bytes(bytes, true)));
    caption->setWordWrap(true);
    caption->setMinimumWidth(370);
    l.addWidget(caption);
    auto *warning = new QLabel(permanent ? "This bypasses the trash and cannot be undone."
                                         : "Disk space may stay in use until you empty the trash.");
    warning->setWordWrap(true);
    l.addWidget(warning);
    auto *cloud = new QLabel("Removing synced items can also remove them from other devices.");
    cloud->setWordWrap(true);
    l.addWidget(cloud);
    auto *list = new QListWidget;
    for (const auto &p : std::as_const(paths))
        list->addItem(native(p));
    list->setMaximumHeight(items.size() > 1 ? 150 : 54);
    l.addWidget(list);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    auto *go =
        buttons->addButton(permanent ? "Delete Immediately" : trashLabel, QDialogButtonBox::DestructiveRole);
    go->setObjectName("danger");
    go->setAutoDefault(false);
    go->setDefault(false);
    buttons->button(QDialogButtonBox::Cancel)->setDefault(true);
    buttons->button(QDialogButtonBox::Cancel)->setFocus();
    connect(buttons, &QDialogButtonBox::rejected, &question, &QDialog::reject);
    connect(go, &QPushButton::clicked, &question, &QDialog::accept);
    l.addWidget(buttons);
    if (question.exec() != QDialog::Accepted) return;
    QString error;
    if (permanent) {
        for (const auto &item : std::as_const(plan)) {
            if (!same(item.path, item.key) ||
                !(item.folder ? QDir().rmdir(item.path) : QFile::remove(item.path))) {
                error = "Stopped at " + native(item.path) + ". Rescanning what remains.";
                break;
            }
        }
    } else {
        QList<Trashed> moved;
        for (const auto &item : items) {
            QString dest;
            if (!same(QFileInfo(item.path).absolutePath(), model.nodes[item.parent].key) ||
                !same(item.path, item.key) || !QFile::moveToTrash(item.path, &dest)) {
                error = "Could not move " + native(item.path) + ". No permanent deletion was attempted.";
                break;
            }
            if (!dest.isEmpty() && same(dest, item.key) && !item.key.endsWith("-0"))
                moved.append({item.path, dest, item.key, model.nodes[item.parent].key});
            else
                error = "Use your system trash to restore items whose identity DiskLens could not verify.";
        }
        if (!moved.isEmpty()) {
            trashHistory.append(std::move(moved));
        } else {
            // A move with no restorable location must not make Undo appear
            // to refer to that operation while silently restoring an older one.
            trashHistory.clear();
        }
    }
    refreshInPlace();
    if (!error.isEmpty()) QMessageBox::information(this, "DiskLens", error);
}
bool Window::Trashed::alreadyRestored() const {
    // A replacement at the same path (or a second hard link while the
    // trashed file still exists) is a conflict, not an external restore.
    return !QFileInfo::exists(location) && same(QFileInfo(original).absolutePath(), parentKey) &&
           same(original, key);
}

bool Window::syncUndo() {
    bool changed = false;
    while (!trashHistory.isEmpty()) {
        auto &batch = trashHistory.last();
        if (batch.removeIf([](const Trashed &item) { return item.alreadyRestored(); })) changed = true;
        if (!batch.isEmpty()) break;
        trashHistory.removeLast();
    }
    restore->setVisible(!trashHistory.isEmpty());
    return changed;
}

void Window::undo() {
    if (scanning || replacement || trashHistory.isEmpty()) return;
    const auto lastTrash = trashHistory.takeLast();
    QList<Trashed> failed;
    for (const auto &t : lastTrash) {
        // A restore can also happen while the window stays active. Consume
        // only this batch, even when every item has already been put back.
        if (t.alreadyRestored()) continue;
        QFileInfo dest(t.original);
        if (dest.exists() || dest.isSymLink() || !same(dest.absolutePath(), t.parentKey) ||
            !same(t.location, t.key) || !QDir().rename(t.location, t.original)) {
            failed.append(t);
            continue;
        }
#ifdef Q_OS_LINUX
        QFileInfo old(t.location);
        if (old.dir().dirName() == "files") {
            auto info = QDir::cleanPath(old.absolutePath() + "/../info/" + old.fileName() + ".trashinfo");
            if (QFileInfo(info).isFile() && !QFileInfo(info).isSymLink()) QFile::remove(info);
        }
#endif
    }
    if (!failed.isEmpty()) trashHistory.append(failed);
    restore->setVisible(!trashHistory.isEmpty());
    if (failed.size() != lastTrash.size()) refreshInPlace();
    if (!failed.isEmpty())
        QMessageBox::warning(this, "Cannot undo",
                             "The original path is occupied, the item changed, or its location is "
                             "unavailable. No existing files were overwritten.");
}

namespace {
bool picturePreview(QVBoxLayout &layout, const Row &r) {
    if (r.size >= 50000000) return false;
    QImageReader image(r.path);
    image.setAutoTransform(true);
    const auto size = image.size();
    if (!size.isValid() || qint64(size.width()) * size.height() > 64000000) return false;
    image.setScaledSize(size.scaled(680, 440, Qt::KeepAspectRatio));
    auto bitmap = image.read();
    if (bitmap.isNull()) return false;
    auto *photo = new QLabel;
    photo->setPixmap(QPixmap::fromImage(bitmap));
    layout.addWidget(photo, 1, Qt::AlignCenter);
    return true;
}

bool textPreview(QVBoxLayout &layout, const Row &r) {
    QFile file(r.path);
    if (!file.open(QIODevice::ReadOnly)) return false;
    auto buffer = file.read(65536);
    if (buffer.isEmpty() || buffer.contains('\0')) return false;
    if (!file.atEnd()) {
        // A UTF-8 character can span the end of the sample.
        for (int i = 0; i < 3 && !buffer.isValidUtf8(); ++i)
            buffer.chop(1);
    }
    if (!buffer.isValidUtf8()) return false;
    auto *text = new QPlainTextEdit(QString::fromUtf8(buffer));
    text->setReadOnly(true);
    text->setMinimumSize(560, 300);
    layout.addWidget(text);
    if (!file.atEnd()) layout.addWidget(new QLabel("Showing the first 64 KiB."));
    return true;
}

#ifdef DISKLENS_PDF
bool pdfPreview(QDialog &dialog, QVBoxLayout &layout, const Row &r) {
    auto *document = new QPdfDocument(&dialog);
    if (document->load(r.path) != QPdfDocument::Error::None || !document->pageCount()) return false;
    auto *image = new QLabel;
    image->setAlignment(Qt::AlignCenter);
    image->setFixedSize(620, 410);
    auto *pages = new QSpinBox;
    pages->setRange(1, document->pageCount());
    pages->setPrefix("Page ");
    pages->setSuffix(" of " + countText(document->pageCount()));
    auto render = [image, document](int n) {
        auto size = document->pagePointSize(n - 1).scaled(image->size(), Qt::KeepAspectRatio);
        if (size.isEmpty()) return;
        auto page = QPixmap::fromImage(document->render(n - 1, (size * 2).toSize()));
        page.setDevicePixelRatio(2);
        image->setPixmap(page);
    };
    QObject::connect(pages, &QSpinBox::valueChanged, &dialog, render);
    layout.addWidget(image, 1, Qt::AlignCenter);
    layout.addWidget(pages, 0, Qt::AlignCenter);
    render(1);
    return true;
}
#endif

#ifdef Q_OS_WIN
bool shellPreview(QVBoxLayout &layout, const Row &r) {
    // Reuse Windows' thumbnail cache without starting third-party handlers.
    auto path = native(r.path).toStdWString();
    IShellItemImageFactory *factory = nullptr;
    if (FAILED(SHCreateItemFromParsingName(path.c_str(), nullptr, IID_PPV_ARGS(&factory)))) return false;
    HBITMAP bitmap = nullptr;
    HRESULT result =
        factory->GetImage({640, 400}, SIIGBF(SIIGBF_THUMBNAILONLY | SIIGBF_INCACHEONLY), &bitmap);
    factory->Release();
    if (FAILED(result) || !bitmap) return false;
    auto image = QImage::fromHBITMAP(bitmap);
    DeleteObject(bitmap);
    if (image.isNull()) return false;
    auto *thumb = new QLabel;
    thumb->setPixmap(QPixmap::fromImage(image));
    layout.addWidget(thumb, 1, Qt::AlignCenter);
    return true;
}
#endif
} // namespace

void Window::preview(const Row &r) {
    if (r.key.isEmpty() || !same(r.path, r.key)) {
        showStatus("Preview unavailable. This entry has changed or cannot be read locally.");
        return;
    }
    QDialog dialog(this);
    dialog.setWindowTitle(r.name);
    dialog.setMinimumWidth(450);
    QVBoxLayout layout(&dialog);
    auto *head = new QHBoxLayout;
    auto *icon = new QLabel;
    icon->setPixmap(glyph(r.id >= 0 ? FolderIcon : FileIcon, pref.muted()).pixmap(38, 38));
    head->addWidget(icon);
    auto *title = new QVBoxLayout;
    auto *name = new QLabel;
    name->setObjectName("heading");
    name->setTextFormat(Qt::PlainText);
    name->setText(fontMetrics().elidedText(r.name, Qt::ElideMiddle, 540));
    title->addWidget(name);
    auto *caption = new QLabel;
    caption->setObjectName("muted");
    caption->setTextFormat(Qt::PlainText);
    caption->setText(pref.bytes(r.allocated) + " on disk   ·   " + pref.bytes(r.size) + " logical size" +
                     (r.modified ? "   ·   " + shortTime(r.modified) : QString()));
    title->addWidget(caption);
    head->addLayout(title, 1);
    layout.addLayout(head);
    if (r.id >= 0 && r.id < model.nodes.size()) {
        auto *stats = new QLabel(countNoun(r.files, "file") + "   ·   " + countNoun(r.folders, "folder"));
        layout.addWidget(stats);
        auto children = model.nodes[r.id].children;
        std::stable_sort(children.begin(), children.end(),
                         [&](int a, int b) { return model.nodes[a].allocated > model.nodes[b].allocated; });
        if (!children.isEmpty()) {
            auto *largest = new QTreeWidget;
            largest->setHeaderLabels({"Largest folders", "On Disk"});
            largest->setRootIsDecorated(false);
            largest->header()->setSectionResizeMode(0, QHeaderView::Stretch);
            for (int i : children) {
                const auto &folder = model.nodes[i];
                if (!pref.hidden && folder.hidden) continue;
                auto *line =
                    new QTreeWidgetItem(largest, QStringList{folder.name, pref.bytes(folder.allocated)});
                line->setIcon(0, glyph(FolderIcon));
                if (largest->topLevelItemCount() == 10) break;
            }
            layout.addWidget(largest);
        }
    } else if (r.id == -1 && QFileInfo(r.path).isFile()) {
        bool rendered = false;
        const auto suffix = QFileInfo(r.path).suffix().toLower();
#ifdef DISKLENS_PDF
        if (suffix == "pdf" && r.size < 100000000) rendered = pdfPreview(dialog, layout, r);
#endif
        if (!rendered && r.kind == "Images") rendered = picturePreview(layout, r);
        if (!rendered && (r.kind == "Code" || r.kind == "Documents" || suffix == "json" || suffix == "xml" ||
                          suffix == "yaml" || suffix == "log" || suffix == "csv" || suffix.isEmpty()))
            rendered = textPreview(layout, r);
#ifdef Q_OS_WIN
        if (!rendered) rendered = shellPreview(layout, r);
#endif
        if (!rendered) layout.addWidget(new QLabel("No inline preview is available for this file."));
    }
    auto *path = new QLabel;
    path->setObjectName("muted");
    path->setTextFormat(Qt::PlainText);
    path->setText(fontMetrics().elidedText(native(r.path), Qt::ElideMiddle, 560));
    path->setToolTip(native(r.path).toHtmlEscaped());
    path->setTextInteractionFlags(Qt::TextSelectableByMouse);
    layout.addWidget(path);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    auto *show = buttons->addButton("Reveal", QDialogButtonBox::ActionRole);
    connect(show, &QPushButton::clicked, &dialog, [this, r] { reveal(r); });
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    layout.addWidget(buttons);
    auto *space = new QShortcut(QKeySequence(Qt::Key_Space), &dialog);
    connect(space, &QShortcut::activated, &dialog, &QDialog::reject);
    dialog.exec();
}
