#include "Window.h"
#include "../Native/Identity.hpp"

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
    QDesktopServices::openUrl(QUrl::fromLocalFile(QFileInfo(row.path).absolutePath()));
#endif
}
void Window::preview(const Row &r) {
    if (!same(r.path, r.key)) return;
    QDialog dialog(this);
    dialog.setWindowTitle(r.name);
    dialog.setMinimumWidth(400);
    QVBoxLayout l(&dialog);
    auto *caption = new QLabel;
    caption->setTextFormat(Qt::PlainText);
    caption->setWordWrap(true);
    caption->setText(native(r.path) + "\n" + pref.bytes(r.allocated) + " on disk   ·   " +
                     pref.bytes(r.size) + " logical size\n" + shortTime(r.modified));
    l.addWidget(caption);
    if (r.id < 0 && r.kind == "Images" && r.size < 50000000) {
        QImageReader image(r.path);
        auto size = image.size();
        if (size.isValid() && qint64(size.width()) * size.height() <= 64000000) {
            image.setScaledSize(size.scaled(680, 440, Qt::KeepAspectRatio));
            auto *photo = new QLabel;
            photo->setPixmap(QPixmap::fromImage(image.read()));
            l.addWidget(photo);
        }
    } else if (r.id < 0 &&
               (r.kind == "Code" || r.path.endsWith(".txt", Qt::CaseInsensitive) || r.path.endsWith(".md"))) {
        QFile file(r.path);
        if (file.open(QIODevice::ReadOnly)) {
            auto *text = new QPlainTextEdit(QString::fromUtf8(file.read(65536)));
            text->setReadOnly(true);
            text->setMinimumSize(560, 300);
            l.addWidget(text);
        }
    }
    auto *close = new QPushButton("Close");
    l.addWidget(close, 0, Qt::AlignRight);
    connect(close, &QPushButton::clicked, &dialog, &QDialog::accept);
    dialog.exec();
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
    if (!r.key.isEmpty() && r.id != 0 && r.id >= -1) {
        m.addSeparator();
        m.addAction(trashLabel + "…", this, [this, items] { removeItems(items, false); });
        m.addAction("Delete Immediately…", this, [this, items] { removeItems(items, true); });
    }
    if (!trashHistory.isEmpty()) m.addAction("Undo " + trashLabel, this, &Window::undo);
    if (!m.isEmpty()) m.exec(pos);
}
void Window::removeItems(QList<Row> items, bool permanent) {
    if (scanning || items.isEmpty() || model.nodes.isEmpty()) return;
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
        if (item.id == 0 || item.id < -1 || item.parent < 0 || item.parent >= model.nodes.size() ||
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
    scan(rootPath);
    if (!error.isEmpty()) QMessageBox::information(this, "DiskLens", error);
}
void Window::undo() {
    if (scanning || trashHistory.isEmpty()) return;
    const auto lastTrash = trashHistory.takeLast();
    QList<Trashed> failed;
    for (const auto &t : lastTrash) {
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
    scan(rootPath);
    if (!failed.isEmpty())
        QMessageBox::warning(this, "Cannot undo",
                             "The original path is occupied, the item changed, or its location is "
                             "unavailable. DiskLens left it in the trash.");
}
