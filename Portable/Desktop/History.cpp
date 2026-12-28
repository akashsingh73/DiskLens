#include "Window.h"
#include <queue>

namespace {
QString recordKey(QString path) {
    return "scans/" + QString::fromLatin1(path.toUtf8().toBase64(QByteArray::Base64UrlEncoding |
                                                                 QByteArray::OmitTrailingEquals));
}
} // namespace
void Window::refreshRecent() {
    recent->clear();
    const auto paths = QSettings().value("recent").toStringList();
    for (const auto &path : paths) {
        const auto h = QJsonDocument::fromJson(QSettings().value(recordKey(path)).toByteArray())
                           .object()["history"]
                           .toArray();
        auto last = h.isEmpty() ? QJsonObject() : h.last().toObject();
        auto text = native(path) + "\n" + pref.bytes(last["allocated"].toInteger(), true) + "  ·  " +
                    shortTime(last["time"].toInteger());
        auto *item = new QListWidgetItem(glyph(FolderIcon), text, recent);
        item->setToolTip(native(path).toHtmlEscaped());
        item->setData(Qt::UserRole, path);
    }
    if (paths.isEmpty()) {
        auto *none = new QListWidgetItem("Folders you scan show up here.", recent);
        none->setFlags(Qt::NoItemFlags);
    }
}
void Window::forget() {
    if (QMessageBox::question(
            this, "Clear history?", "Remove all recent scans and folder history from DiskLens?",
            QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Yes)
        return;
    QSettings s;
    s.remove("recent");
    s.remove("scans");
    history = {};
    baseline = {};
    baseRoot.clear();
    baseTime = 0;
    changes.clear();
    deltas.clear();
    refreshRecent();
    if (!model.nodes.isEmpty()) {
        updateSummary();
        showView();
    }
}

qint64 Window::previousSize(const QString &path) const {
    const auto entries = QJsonDocument::fromJson(QSettings().value(recordKey(path)).toByteArray())
                             .object()["history"]
                             .toArray();
    return entries.isEmpty() ? 0 : entries.last().toObject()["allocated"].toInteger();
}

// Only store complete sibling lists. Otherwise an item omitted at the
// snapshot boundary would look like a new folder on the next scan.
QJsonObject Window::snapshot() const {
    struct Candidate {
        int id, depth;
        QString path;
    };
    auto less = [this](const Candidate &a, const Candidate &b) {
        auto x = model.nodes[a.id].allocated, y = model.nodes[b.id].allocated;
        if (x != y) return x < y;
        return a.depth == b.depth ? a.path > b.path : a.depth > b.depth;
    };
    std::priority_queue<Candidate, std::vector<Candidate>, decltype(less)> queue(less);
    queue.push({0, 0, rootPath});
    QJsonObject saved;
    int budget = 2000;
    while (!queue.empty()) {
        const auto current = queue.top();
        queue.pop();
        const auto &n = model.nodes[current.id];
        if (n.children.size() > budget || n.pending || n.cloud) continue;
        int below = 0;
        QJsonObject children;
        for (int id : n.children) {
            const auto &b = model.nodes[id];
            below += b.unreadable;
            if (b.pending || b.cloud) continue;
            children[b.name] = QJsonObject{{"key", b.key}, {"bytes", b.allocated}};
            if (current.depth + 1 < 4) queue.push({id, current.depth + 1, model.path(id)});
        }
        if (n.unreadable > below) continue;
        budget -= int(children.size());
        saved[current.path] =
            QJsonObject{{"bytes", n.allocated}, {"direct", n.directAllocated}, {"children", children}};
    }
    return saved;
}

void Window::remember() {
    QSettings s;
    auto paths = s.value("recent").toStringList();
    auto key = recordKey(rootPath);
    history = QJsonDocument::fromJson(s.value(key).toByteArray()).object()["history"].toArray();
    // The newest matching snapshot can come from scanning a parent folder.
    for (const auto &ancestor : std::as_const(paths)) {
        if (ancestor != rootPath && !rootPath.startsWith(ancestor + (ancestor.endsWith('/') ? "" : "/")))
            continue;
        auto saved = QJsonDocument::fromJson(s.value(recordKey(ancestor)).toByteArray()).object();
        auto opened = saved["opened"].toObject();
        auto items = saved["history"].toArray();
        if (items.isEmpty()) continue;
        auto last = items.last().toObject();
        if (!opened.contains(rootPath)) {
            if (ancestor != rootPath) continue;
            // Older versions saved a truncated list. Only compare the total.
            opened[rootPath] = QJsonObject{{"bytes", last["allocated"]}};
        }
        baseline = opened;
        baseRoot = ancestor;
        baseTime = last["time"].toInteger();
        break;
    }
    recordChanges();
    const auto &root = model.nodes.first();
    history.append(QJsonObject{{"time", QDateTime::currentSecsSinceEpoch()},
                               {"allocated", root.allocated},
                               {"size", root.size},
                               {"files", root.files},
                               {"folders", root.folders}});
    while (history.size() > 60)
        history.removeFirst();
    paths.removeAll(rootPath);
    paths.prepend(rootPath);
    while (paths.size() > 16)
        s.remove(recordKey(paths.takeLast()));
    s.setValue("recent", paths);
    s.setValue(key, QJsonDocument(QJsonObject{{"opened", snapshot()}, {"history", history}})
                        .toJson(QJsonDocument::Compact));
}
void Window::recordChanges() {
    deltas.clear();
    changes.clear();
    if (!baseline.contains(rootPath)) return;
    deltas[0] = model.nodes.first().allocated - baseline.value(rootPath).toObject()["bytes"].toInteger();
    // Walk just the parents the baseline actually opened. Skip branches
    // missing on either side so a removed subtree contributes one row.
    QList<int> parents{0};
    while (!parents.isEmpty()) {
        int id = parents.takeFirst();
        const auto &n = model.nodes[id];
        auto path = model.path(id);
        auto record = baseline.value(path).toObject();
        if (!record.contains("children") || n.pending || n.cloud) continue;
        int unreadable = 0;
        for (int c : n.children)
            unreadable += model.nodes[c].unreadable;
        if (n.unreadable > unreadable) continue;
        auto old = record["children"].toObject();
        qint64 direct = n.directAllocated - record["direct"].toInteger();
        if (direct && (!id || !n.children.isEmpty() || !old.isEmpty())) {
            auto r = folderRow(looseId(id));
            r.change = direct;
            r.note = direct > 0 ? "Grew" : "Shrank";
            changes.append(r);
        }
        QHash<QString, QString> previousNames;
        for (auto it = old.constBegin(); it != old.constEnd(); ++it)
            previousNames.insert(it.value().toObject()["key"].toString(), it.key());
        for (int c : n.children) {
            const auto &b = model.nodes[c];
            if (b.pending || b.cloud) {
                old.remove(b.name);
                continue;
            }
            auto r = folderRow(c);
            QString name = old.contains(r.name) ? r.name : previousNames.value(b.key);
            if (old.contains(name)) {
                auto before = old.take(name).toObject();
                r.change = r.allocated - before["bytes"].toInteger();
                deltas[c] = *r.change;
                if (name != r.name)
                    r.note = "Renamed from " + name;
                else {
                    if (baseline.contains(r.path)) parents.append(c);
                    if (!*r.change) continue;
                    r.note = *r.change > 0 ? "Grew" : "Shrank";
                }
            } else {
                r.note = "New folder";
                r.change = r.allocated;
                deltas[c] = r.allocated;
                if (!r.allocated) continue;
            }
            changes.append(r);
        }
        for (auto it = old.constBegin(); it != old.constEnd(); ++it) {
            Row r;
            r.name = it.key();
            r.path = QDir(path).filePath(r.name);
            r.change = -it.value().toObject()["bytes"].toInteger();
            if (!*r.change) continue;
            r.note = "No longer in scan";
            changes.append(r);
        }
    }
    std::stable_sort(changes.begin(), changes.end(),
                     [](const Row &a, const Row &b) { return std::abs(*a.change) > std::abs(*b.change); });
}

// Completing a deferred read updates this scan, never another window's scan.
void Window::updateSnapshot() {
    if (history.isEmpty()) return;
    QSettings prefs;
    const auto key = recordKey(rootPath);
    auto saved = QJsonDocument::fromJson(prefs.value(key).toByteArray()).object();
    if (saved["history"].toArray() != history) return;
    const auto &r = model.nodes.first();
    auto last = history.last().toObject();
    last["allocated"] = r.allocated;
    last["size"] = r.size;
    last["files"] = r.files;
    last["folders"] = r.folders;
    history[history.size() - 1] = last;
    saved["history"] = history;
    saved["opened"] = snapshot();
    prefs.setValue(key, QJsonDocument(saved).toJson(QJsonDocument::Compact));
}
