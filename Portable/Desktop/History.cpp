#include "Window.h"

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
    changes.clear();
    deltas.clear();
    refreshRecent();
    if (!model.nodes.isEmpty()) {
        updateSummary();
        showView();
    }
}

void Window::remember() {
    QSettings s;
    auto paths = s.value("recent").toStringList();
    paths.removeAll(rootPath);
    paths.prepend(rootPath);
    while (paths.size() > 16)
        s.remove(recordKey(paths.takeLast()));
    s.setValue("recent", paths);
    const auto key = recordKey(rootPath);
    auto previous = QJsonDocument::fromJson(s.value(key).toByteArray()).object();
    const auto &root = model.nodes.first();
    history = previous["history"].toArray();
    if (!history.isEmpty()) deltas[0] = root.allocated - history.last().toObject()["allocated"].toInteger();
    history.append(QJsonObject{{"time", QDateTime::currentSecsSinceEpoch()},
                               {"allocated", root.allocated},
                               {"size", root.size},
                               {"files", root.files},
                               {"folders", root.folders}});
    while (history.size() > 60)
        history.removeFirst();
    QJsonArray snapshot;
    QList<int> ids;
    for (int i = 1; i < model.nodes.size(); ++i) {
        int depth = 0;
        for (int j = i; j > 0 && depth <= 4; j = model.nodes[j].parent)
            ++depth;
        if (depth > 4) break; // Scanner records arrive breadth first.
        ids.append(i);
    }
    std::partial_sort(ids.begin(), ids.begin() + qMin(512, int(ids.size())), ids.end(),
                      [this](int a, int b) { return model.nodes[a].allocated > model.nodes[b].allocated; });
    if (ids.size() > 512) ids.resize(512);
    for (int i : std::as_const(ids)) {
        const auto &b = model.nodes[i];
        snapshot.append(QJsonObject{{"path", model.path(i)}, {"bytes", b.allocated}, {"key", b.key}});
    }
    if (history.size() > 1) recordChanges(previous["snapshot"].toArray());
    auto data = QJsonDocument(QJsonObject{{"snapshot", snapshot}, {"history", history}})
                    .toJson(QJsonDocument::Compact);
    s.setValue(key, data);
}

void Window::recordChanges(const QJsonArray &previous) {
    QHash<QString, QJsonObject> old;
    QHash<QString, QString> keys;
    for (auto value : previous) {
        auto record = value.toObject();
        auto path = record["path"].toString();
        old.insert(path, record);
        keys.insert(record["key"].toString(), path);
    }
    for (int i = 1; i < model.nodes.size(); ++i) {
        int depth = 0;
        for (int j = i; j > 0 && depth <= 4; j = model.nodes[j].parent)
            ++depth;
        if (depth > 4) break;
        auto r = folderRow(i);
        QString path = old.contains(r.path) ? r.path : keys.value(r.key);
        if (!old.contains(path) && previous.size() >= 512) continue;
        if (old.contains(path)) {
            auto before = old.take(path);
            r.change = r.allocated - before["bytes"].toInteger();
            if (path != r.path)
                r.note = "Renamed from " + native(path);
            else if (!*r.change)
                continue;
            else
                r.note = *r.change > 0 ? "Grew" : "Shrank";
        } else {
            r.note = "New folder";
            r.change = r.allocated;
        }
        deltas[i] = *r.change;
        changes.append(r);
    }
    for (auto before : std::as_const(old)) {
        Row r;
        r.path = before["path"].toString();
        r.name = r.path.section('/', -1);
        r.change = -before["bytes"].toInteger();
        r.note = "No longer in scan";
        changes.append(r);
    }
    std::stable_sort(changes.begin(), changes.end(),
                     [](const Row &a, const Row &b) { return std::abs(*a.change) > std::abs(*b.change); });
}
