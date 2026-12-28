#include "Window.h"
#include "../Native/Identity.hpp"

namespace {
QLabel *textLabel(QString text, QString style = {}, bool wrap = false) {
    auto *label = new QLabel;
    label->setTextFormat(Qt::PlainText);
    label->setObjectName(style);
    label->setText(text);
    label->setWordWrap(wrap);
    if (wrap) label->setMinimumWidth(100);
    return label;
}
QPushButton *choice(QString text, QString name = "plain") {
    auto *button = new QPushButton(text);
    button->setObjectName(name);
    button->setCursor(Qt::PointingHandCursor);
    return button;
}
QVBoxLayout *panel(QVBoxLayout *l) {
    auto *frame = new QFrame;
    frame->setObjectName("panel");
    auto *body = new QVBoxLayout(frame);
    body->setContentsMargins(16, 14, 16, 14);
    body->setSpacing(9);
    l->addWidget(frame);
    return body;
}
QLabel *badge(Glyph glyphId, QColor color) {
    auto *icon = textLabel({}, "badge");
    icon->setPixmap(glyph(glyphId, color).pixmap(20, 20));
    icon->setAlignment(Qt::AlignCenter);
    icon->setFixedSize(34, 34);
    return icon;
}
struct Group {
    QString name, reason;
    QList<Row> items;
    qint64 bytes = 0;
    bool keepFolder = false, trash = false;
};
bool toolLocation(QString path) {
    const auto parts = path.toLower().split('/', Qt::SkipEmptyParts);
    for (const auto &part : parts) {
        if (part.startsWith('.') || part.endsWith(".app") || part.endsWith(".framework") ||
            part == "appdata" || part == "library" || part == "program files" ||
            part == "program files (x86)" || part == "windows" || part == "$recycle.bin" ||
            part == "node_modules")
            return true;
    }
    return path.startsWith("/usr/") || path.startsWith("/opt/") || path.startsWith("/var/");
}
} // namespace

void Window::showReview(bool ages) {
    if (auto *old = review->takeWidget()) old->deleteLater();
    auto *page = new QWidget;
    page->setObjectName("base");
    auto *layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 16, 16, 16);
    layout->setSpacing(14);
    review->setWidget(page);
    views->setCurrentWidget(review);
    auto *header = new QHBoxLayout;
    auto *picture = textLabel({});
    picture->setPixmap(glyph(ages ? ClockIcon : IdeaIcon, pref.accent()).pixmap(19, 19));
    header->addWidget(picture);
    header->addWidget(textLabel(ages ? "Last modified" : "Suggestions", "heading"));
    auto *subtitle = textLabel("Whole scan", "muted");
    header->addWidget(subtitle);
    header->addStretch();
    layout->addLayout(header);
    if (ages) {
        auto groups = summary["ages"].toArray();
        qint64 stale = 0, peak = 1, totalBytes = 0;
        for (int i = 0; i < groups.size(); ++i) {
            auto value = groups[i].toObject()["allocated"].toInteger();
            peak = qMax(peak, value);
            totalBytes += value;
            if (i >= 5) stale += value;
        }
        if (stale) {
            auto *row = new QHBoxLayout;
            panel(layout)->addLayout(row);
            row->addWidget(badge(ClockIcon, QColor("#ed8928")));
            auto *note = new QVBoxLayout;
            note->addWidget(textLabel(pref.bytes(stale) + " hasn’t changed in over a year", "heading", true));
            note->addWidget(
                textLabel(pref.percent(double(stale) / totalBytes) +
                              " of this scan. Review older files before archiving or removing them.",
                          "muted", true));
            row->addLayout(note, 1);
        }
        auto *grid = new QGridLayout;
        grid->setHorizontalSpacing(12);
        grid->setVerticalSpacing(16);
        panel(layout)->addLayout(grid);
        for (int i = 0; i < groups.size(); ++i) {
            auto record = groups[i].toObject();
            auto value = record["allocated"].toInteger();
            auto color = QColor::fromHsvF(.38 * (1. - i / 7.), .64, .86);
            auto *dot = textLabel({});
            dot->setFixedSize(9, 9);
            dot->setStyleSheet("background:" + color.name() + ";border-radius:4px;");
            grid->addWidget(dot, i, 0);
            grid->addWidget(textLabel(record["name"].toString(), "ageBand"), i, 1);
            auto *bar = new QProgressBar;
            bar->setRange(0, 10000);
            bar->setValue(int(10000. * value / peak));
            bar->setTextVisible(false);
            bar->setFixedHeight(12);
            bar->setMinimumWidth(35);
            bar->setStyleSheet("QProgressBar::chunk{background:" + color.name() + ";border-radius:5px;}");
            grid->addWidget(bar, i, 2);
            grid->addWidget(textLabel(pref.bytes(value)), i, 3, Qt::AlignRight);
            grid->addWidget(textLabel(pref.percent(totalBytes ? double(value) / totalBytes : 0), "muted"), i,
                            4, Qt::AlignRight);
            grid->addWidget(textLabel(countNoun(record["count"].toInteger(), "file"), "muted"), i, 5,
                            Qt::AlignRight);
        }
        grid->setColumnStretch(2, 1);
        layout->addStretch();
        showStatus("Age is based on the last modification date.");
        return;
    }

    QList<Group> groups;
    QSet<int> handled;
#ifdef Q_OS_WIN
    const QString appCache;
#else
    const auto appCache = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation);
#endif
    const auto cacheName = QFileInfo(appCache).fileName().toLower();
    const auto userTrash =
        QDir::cleanPath(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + "/Trash");
    for (int i = 1; i < model.nodes.size(); ++i) {
        const auto &b = model.nodes[i];
        if (handled.contains(b.parent)) {
            handled.insert(i);
            continue;
        }
        if ((!b.files && !b.folders) || !b.allocated || b.pending || b.cloud) continue;
        auto name = b.name.toLower();
        const auto parent = model.nodes[b.parent].name.toLower();
        QString category, reason;
        bool keep = false, trash = false;
        if (name == "node_modules" && !toolLocation(model.path(b.parent))) {
            category = "node_modules";
            reason = "Installed project dependencies. Restore them with your package manager before running "
                     "the project again.";
        } else if (name == "__pycache__" && !toolLocation(model.path(b.parent))) {
            category = "Python bytecode";
            reason = "Python generates these files again when a module loads.";
        } else if (name == ".npm" || name == "npm-cache") {
            category = "npm cache";
            keep = true;
            reason = "Packages npm downloaded. Close package managers first.";
        } else if (name == "caches" && parent == ".gradle") {
            category = "Gradle cache";
            keep = true;
            reason = "Gradle downloads these build dependencies again when needed.";
        } else if (name == "repository" && parent == ".m2") {
            category = "Maven repository";
            keep = true;
            reason = "Check for locally installed packages before removing downloaded dependencies.";
        } else if (name == "registry" && parent == ".cargo") {
            category = "Cargo registry";
            keep = true;
            reason = "Local copies of crates. Cargo may need network access to restore them.";
        } else if (name == ".build" || name == "deriveddata") {
            category = "Build products";
            reason = "Review generated build output. Your next build may take longer.";
        } else if (name == "packages" && parent == ".nuget") {
            category = "NuGet packages";
            keep = true;
            reason = "Downloaded .NET dependencies. Restore projects to fetch them again.";
        } else if (name == "cache" && (parent == "pip" || parent == "yarn" || parent == "uv")) {
            category = "Package caches";
            keep = true;
            reason = "Downloaded package archives. Rebuilding a project may require a network connection.";
        } else if ((name == "docker" && (parent == "local" || parent == "lib" || parent == "share")) ||
                   (name == "desktop" && parent == ".docker")) {
            category = "Docker data";
            reason = "Images, containers and volumes may include databases. Manage them in Docker.";
        } else if (name == "backup" && parent == "mobilesync") {
            category = "Device backups";
            reason =
                "Local backups of phones and tablets. Review recovery copies before removing old backups.";
        } else if (name == ".cache" ||
                   (!appCache.isEmpty() && name == cacheName && model.path(i) == appCache) ||
                   ((name == "pip" || name == "cache") && parent == "local")) {
            category = "Tool caches";
            keep = true;
            reason = "Apps may recreate these files. Quit affected apps first.";
        } else if (name == "downloads" &&
                   model.path(i) == QStandardPaths::writableLocation(QStandardPaths::DownloadLocation)) {
            category = "Downloads";
            keep = true;
            reason = "These may include personal files. Review them individually before removing anything.";
        } else if ((name == "trash" && model.path(i) == userTrash) ||
                   (name == "$recycle.bin" && b.parent == 0)) {
            category = "System trash";
            trash = true;
            reason = "Items still use disk space until you empty the trash. Review them in the file manager.";
        } else
            continue;
        handled.insert(i);
        auto found =
            std::find_if(groups.begin(), groups.end(), [&](const Group &g) { return g.name == category; });
        if (found == groups.end()) {
            groups.append({category, reason, {}, 0, keep, trash});
            found = groups.end() - 1;
        }
        found->items.append(folderRow(i));
        found->bytes += b.allocated;
    }
    auto bigger = [](const Row &a, const Row &b) { return a.allocated > b.allocated; };
    std::sort(groups.begin(), groups.end(), [](const Group &a, const Group &b) { return a.bytes > b.bytes; });
    qint64 sum = 0;
    for (auto &g : groups) {
        std::sort(g.items.begin(), g.items.end(), bigger);
        sum += g.bytes;
        auto *card = panel(layout);
        auto *row = new QHBoxLayout;
        row->addWidget(badge(g.trash ? DiskIcon : FolderIcon, pref.accent()));
        auto *description = new QVBoxLayout;
        description->setSpacing(3);
        description->addWidget(textLabel(
            g.name + (g.items.size() > 1 ? "   ·   " + countNoun(g.items.size(), "folder") : QString()),
            "heading"));
        description->addWidget(textLabel(g.reason, "muted", true));
        row->addLayout(description, 1);
        auto *amount = new QVBoxLayout;
        amount->addWidget(textLabel(pref.bytes(g.bytes), "heading"), 0, Qt::AlignRight);
        amount->addWidget(
            textLabel(pref.percent(double(g.bytes) / qMax<qint64>(1, model.nodes[0].allocated)) + " of scan",
                      "muted"),
            0, Qt::AlignRight);
        row->addLayout(amount);
        card->addLayout(row);
        auto canMove = !incomplete && !replacement && g.name != "Downloads" && g.name != "Docker data" &&
                       g.name != "Device backups" && !g.trash;
        auto *actions = new QHBoxLayout;
        auto *show = choice("Show in DiskLens", "showFolder");
#ifdef Q_OS_WIN
        const QString bin = "Recycle Bin";
#else
        const QString bin = "Trash";
#endif
        auto *revealButton = choice(g.trash ? "Open " + bin : "Reveal");
        actions->addWidget(revealButton);
        actions->addWidget(show);
        auto *move = choice((g.keepFolder ? "Move Contents to " : "Move to ") + bin + "…", "moveSuggestion");
        if (canMove)
            actions->addWidget(move);
        else
            delete move;
        auto *which = new QComboBox;
        which->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        for (const auto &item : std::as_const(g.items))
            which->addItem(native(item.path) + "   ·   " + pref.bytes(item.allocated));
        if (g.items.size() == 1) {
            which->setParent(page);
            which->hide();
            auto *path = textLabel(native(g.items.first().path), "muted", true);
            path->setTextInteractionFlags(Qt::TextSelectableByMouse);
            card->addWidget(path);
        } else
            card->addWidget(which);
        auto selected = [items = g.items, which] { return items.value(which->currentIndex()); };
        connect(show, &QPushButton::clicked, this, [this, selected] {
            auto r = selected();
            tabs->setCurrentIndex(Details);
            enter(r.id);
        });
        connect(revealButton, &QPushButton::clicked, this, [this, selected, isTrash = g.trash] {
            if (isTrash)
                openTrash();
            else
                reveal(selected());
        });
        if (canMove)
            connect(move, &QPushButton::clicked, this, [this, selected, keep = g.keepFolder] {
                if (keep)
                    trashContents(selected());
                else
                    removeItems({selected()}, false);
            });
        if (canMove && g.items.size() > 1 && !g.keepFolder) {
            auto *all = choice("Move All to " + bin + "…");
            connect(all, &QPushButton::clicked, this, [this, items = g.items] { removeItems(items, false); });
            actions->addWidget(all);
        }
        actions->addStretch();
        card->addLayout(actions);
    }
    subtitle->setText(pref.bytes(sum) + " in " + countNoun(groups.size(), "group"));
    if (groups.isEmpty())
        layout->addWidget(textLabel("No common cache or build folders found in this scan.", "muted"));
    layout->addStretch();
    showStatus("Review each location. Removing a folder can affect projects and synced devices.");
}

void Window::openTrash() {
#ifdef Q_OS_WIN
    QProcess::startDetached("explorer.exe", {"shell:RecycleBinFolder"});
#else
    QDesktopServices::openUrl(QUrl("trash:///"));
#endif
}

void Window::trashContents(Row folder) {
    if (replacement || incomplete || scanning || folder.id <= 0 || folder.id >= model.nodes.size()) return;
    DLInfo current{};
    auto *cursor = dl_open(folder.path.toUtf8().constData(), &current);
    auto refuse = [this] {
        QMessageBox::information(
            this, "Review folder",
            "The folder has changed or contains protected entries. Rescan and review it individually.");
    };
    if (!cursor) {
        refuse();
        return;
    }
    std::unique_ptr<DLDirectory, decltype(&dl_close)> guard(cursor, dl_close);
    if (identity(current) != folder.key) {
        refuse();
        return;
    }
    const auto &node = model.nodes[folder.id];
    QHash<QString, int> children;
    for (int i : node.children)
        children[model.nodes[i].name] = i;
    QList<Row> items;
    int files = 0;
    qint64 bytes = 0;
    for (;;) {
        DLInfo f{};
        const char *raw = nullptr;
        int status = dl_next(cursor, &f, &raw);
        if (!status) break;
        if (status != 1 || !raw || !QByteArrayView(raw).isValidUtf8() || f.skipped || f.symlink ||
            f.device != current.device || f.mount_id != current.mount_id || items.size() >= 4096) {
            refuse();
            return;
        }
        auto name = QString::fromUtf8(raw);
        if (f.directory) {
            if (!children.contains(name)) {
                refuse();
                return;
            }
            items.append(folderRow(children.take(name)));
        } else {
            Row file;
            file.name = name;
            file.path = QDir(folder.path).filePath(name);
            file.key = identity(f);
            file.parent = folder.id;
            file.allocated = f.allocated;
            file.size = f.size;
            file.modified = f.modified;
            items.append(file);
            ++files;
            bytes += file.allocated;
        }
    }
    guard.reset();
    if (!children.isEmpty() || files != node.directFiles || bytes != node.directAllocated) {
        refuse();
        return;
    }
    removeItems(items, false);
}
