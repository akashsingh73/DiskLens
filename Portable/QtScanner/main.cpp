#include "../SearchTerms.hpp"
// Standalone scanner for desktop builds without a Swift runtime. It uses the
// same native directory readers and JSON protocol as the Swift CLI. Tests
// compare both implementations on the same tree, including every outline row.
#include "../Native/Identity.hpp"
#include <QtCore>
#include <algorithm>
#include <array>
#include <cstdio>
#include <deque>
#include <iostream>
#include <memory>
#include <queue>

namespace {
using Object = QJsonObject;
using Array = QJsonArray;

void writeBytes(const QByteArray &bytes, FILE *stream = stdout) {
    if (std::fwrite(bytes.constData(), 1, size_t(bytes.size()), stream) != size_t(bytes.size()) ||
        std::fflush(stream) != 0)
        std::exit(1);
}
void send(const Object &value) {
    writeBytes(QJsonDocument(value).toJson(QJsonDocument::Compact) + '\n');
}
QString joined(const QString &parent, const QString &name) {
    return parent + (parent.endsWith('/') ? "" : "/") + name;
}
struct Counts {
    qint64 size = 0, allocated = 0;
    int files = 0;
    void add(const DLInfo &f) {
        size += f.size;
        allocated += f.allocated;
        ++files;
    }
    void merge(const Counts &c) {
        size += c.size;
        allocated += c.allocated;
        files += c.files;
    }
    Object group(const QString &name, const char *counter = "count") const {
        return {{"name", name}, {"size", size}, {"allocated", allocated}, {counter, files}};
    }
};

struct Folder {
    QString name, key;
    int parent = -1;
    bool pending = true, cloud = false;
    bool hidden = false, hasLinks = false;
    int folders = 0, unreadable = 0;
    qint64 modified = 0, directoryBytes = 0;
    Counts direct, total;
    QList<int> children;
    Object outline() const {
        return {{"name", name},
                {"parent", parent},
                {"key", key},
                {"hidden", hidden},
                {"pending", pending},
                {"cloud", cloud},
                {"files", total.files},
                {"size", total.size},
                {"allocated", total.allocated},
                {"directSize", direct.size},
                {"directFiles", direct.files},
                {"directAllocated", direct.allocated},
                {"folders", folders},
                {"modified", modified},
                {"unreadable", unreadable}};
    }
};

struct File {
    QString path, key;
    qint64 size, allocated, modified;
    int parent;
    bool hidden, counted;
    Object json() const {
        return {{"path", path},         {"key", key},       {"size", size},     {"allocated", allocated},
                {"modified", modified}, {"parent", parent}, {"hidden", hidden}, {"counted", counted}};
    }
    // Put the smallest candidate at the top of the heap.
    bool operator<(const File &b) const {
        if (allocated != b.allocated) return allocated > b.allocated;
        if (size != b.size) return size > b.size;
        return path < b.path;
    }
};
File describe(const DLInfo &info, const QString &dir, const QString &name, int id, bool counted = true) {
    return {joined(dir, name), identity(info), info.size, counted ? info.allocated : 0, info.modified, id,
            bool(info.hidden), counted};
}
struct Ranked {
    int limit;
    struct Order {
        bool logical;
        bool operator()(const File &a, const File &b) const {
            if (logical && a.size != b.size) return a.size > b.size;
            return a < b;
        }
    };
    bool logical;
    std::priority_queue<File, std::vector<File>, Order> heap;
    explicit Ranked(int count, bool bySize = false) : limit(count), logical(bySize), heap(Order{bySize}) {}
    void offer(const DLInfo &info, const QString &dir, const QString &name, int id, bool counted = true) {
        if (!limit || (int(heap.size()) == limit &&
                       (logical ? info.size < heap.top().size : info.allocated < heap.top().allocated)))
            return;
        heap.push(describe(info, dir, name, id, counted));
        if (int(heap.size()) > limit) heap.pop();
    }
    Array sorted() {
        QList<Object> list;
        while (!heap.empty()) {
            list.prepend(heap.top().json());
            heap.pop();
        }
        Array result;
        for (const auto &item : std::as_const(list))
            result.append(item);
        return result;
    }
};

QString extension(const QString &name) {
    auto at = name.lastIndexOf('.');
    if (at <= 0 || at == name.size() - 1) return "No extension";
    auto suffix = name.mid(at + 1);
    return suffix.toUtf8().size() > 12 ? "No extension" : "." + suffix.toLower();
}

// Read one directory at a time. Always check the original file ID on reopening.
// Names and filesystem identifiers come exclusively from the platform reader.
template <class Visitor>
bool enumerate(const QString &path, Folder &node, bool initial, bool readCloud, Visitor visit,
               bool *interrupted = nullptr, DLInventory *inventory = nullptr, bool root = false) {
    if (!initial && (node.pending || node.cloud)) return false;
    DLInfo info{};
    std::unique_ptr<DLDirectory, decltype(&dl_close)> dir(
        dl_scan_open(path.toUtf8().constData(), &info, readCloud), dl_close);
    if (!dir || (!node.key.isEmpty() && node.key != identity(info))) return false;
    const auto utf8 = path.toUtf8();
    if (root) dl_inventory_write(inventory, utf8.constData(), "", &info);
    if (initial) {
        node.key = identity(info);
        node.directoryBytes = info.allocated;
        node.cloud = info.cloud && !readCloud;
    }
    unsigned items = 0;
    for (;;) {
        if (interrupted && !(items++ % 512) && dl_stop_requested()) {
            *interrupted = true;
            return false;
        }
        DLInfo child{};
        const char *raw = nullptr;
        int result = dl_next(dir.get(), &child, &raw);
        if (result <= 0) return result == 0;
        if (result != 1 || !raw || !QByteArrayView(raw).isValidUtf8()) {
            visit(child, QString());
            continue;
        }
        if (info.device != child.device || info.mount_id != child.mount_id) child.skipped = 1;
        if (!child.skipped) dl_inventory_write(inventory, utf8.constData(), raw, &child);
        visit(child, QString::fromUtf8(raw));
    }
}

class Scan {
    std::deque<Folder> nodes;
    QString root;
    Ranked largest;
    QHash<QString, Counts> types;
    QHash<int, QHash<QString, QString>> duplicateNames;
    bool counted(int i, const QString &name, const DLInfo &info) const {
        if (info.links <= 1 || !nodes[i].hasLinks) return true;
        return duplicateNames.value(i).value(name) != identity(info);
    }
    std::array<Counts, 8> ages{};
    int duplicates = 0, skipped = 0, errors = 0;
    bool incomplete = false;
    const bool readCloud;
    int count() const { return int(nodes.size()); }
    QString path(int id) const {
        if (!id) return root;
        QStringList parts;
        for (int i = id; i > 0; i = nodes[i].parent)
            parts.prepend(nodes[i].name);
        return joined(root, parts.join('/'));
    }
    Object folder(int id) const {
        const auto &n = nodes[id];
        auto value = n.outline();
        for (auto key : {"key", "modified", "pending", "cloud"})
            value.remove(key);
        if (!id) value.remove("parent");
        value["id"] = id;
        value["path"] = path(id);
        value["directoryAllocated"] = n.directoryBytes;
        value["childCount"] = int(n.children.size());
        return value;
    }

  public:
    Scan(int top, bool cloud) : largest(top), readCloud(cloud) {}
    bool walk(const QString &input, bool live) {
        std::unique_ptr<char, decltype(&dl_free)> resolved(dl_absolute(input.toUtf8().constData()), dl_free);
        if (!resolved) return false;
        root = QString::fromUtf8(resolved.get());
        std::unique_ptr<DLInventory, decltype(&dl_inventory_close)> inventory(
            live ? dl_inventory_open(resolved.get()) : nullptr, dl_inventory_close);
        auto &first = nodes.emplace_back();
        first.name = root.section('/', -1, -1, QString::SectionSkipEmpty);
        if (first.name.isEmpty()) first.name = root;
        QSet<QString> links, seen;
        int sent = 0, updated = 0;
        const auto now = QDateTime::currentSecsSinceEpoch();
        QElapsedTimer clock;
        clock.start();
        qint64 last = -200, lastPreview = 0, entries = 0;
        Counts progress;
        auto update = [&](int through, const QString &reading, bool force = false) {
            auto ms = clock.elapsed();
            if (!live || (!force && ms - last < 150 && ms - lastPreview < 300)) return;
            last = ms;
            Object data{{"reading", reading},
                        {"files", progress.files},
                        {"folders", count() - 1},
                        {"allocated", progress.allocated}};
            if (force || ms - lastPreview >= 300) {
                lastPreview = ms;
                Array parts;
                auto append = [&](int index) {
                    auto &n = nodes[index];
                    parts.append(Object{{"id", index},
                                        {"name", n.name},
                                        {"key", n.key},
                                        {"parent", n.parent},
                                        {"hidden", n.hidden},
                                        {"directSize", n.direct.size},
                                        {"directoryBytes", n.directoryBytes},
                                        {"directAllocated", n.direct.allocated},
                                        {"modified", n.modified},
                                        {"directFiles", n.direct.files},
                                        {"pending", n.pending},
                                        {"cloud", n.cloud},
                                        {"unreadable", n.unreadable}});
                };
                for (int j = updated; j < qMin(sent, through + 1); ++j)
                    append(j);
                for (int j = sent; j < count(); ++j)
                    append(j);
                sent = count();
                updated = through;
                data["branches"] = parts;
            }
            send({{"event", "progress"}, {"progress", data}});
        };
        for (int i = 0; i < count(); ++i) {
            auto &node = nodes[i];
            if (node.cloud) continue;
            const auto dir = path(i);
            if (i == 0) update(i, dir);
            bool ok = enumerate(
                dir, node, true, readCloud,
                [&](const DLInfo &f, const QString &name) {
                    if (!(++entries % 512)) update(i, dir);
                    if (name.isNull()) {
                        ++errors;
                        return;
                    }
                    if (f.skipped) {
                        ++skipped;
                        return;
                    }
                    if (f.directory) {
                        auto key = identity(f);
                        if (key == first.key || seen.contains(key)) {
                            ++skipped;
                            return;
                        }
                        seen.insert(key);
                        int index = count();
                        node.children.append(index);
                        auto &child = nodes.emplace_back();
                        child.name = name;
                        child.key = key;
                        child.parent = i;
                        child.hidden = f.hidden;
                        child.cloud = f.cloud && !readCloud;
                        child.pending = !child.cloud;
                        return;
                    }
                    if (f.links > 1) {
                        auto key = identity(f);
                        if (links.contains(key)) {
                            node.hasLinks = true;
                            duplicateNames[i].insert(name, key);
                            ++duplicates;
                            return;
                        }
                        links.insert(key);
                    }
                    node.direct.add(f);
                    node.modified = std::max(node.modified, qint64(f.modified));
                    progress.add(f);
                    largest.offer(f, dir, name, i);
                    types[f.symlink ? QString("Symbolic link") : extension(name)].add(f);
                    constexpr int bands[] = {7, 30, 91, 182, 365, 730, 1826};
                    auto days = std::max(qint64(0), now - qint64(f.modified)) / 86400;
                    ages[std::upper_bound(std::begin(bands), std::end(bands), days) - std::begin(bands)].add(
                        f);
                },
                live ? &incomplete : nullptr, inventory.get(), i == 0);
            if (incomplete) break;
            node.pending = false;
            if (!ok) {
                if (!i && node.key.isEmpty()) return false;
                ++node.unreadable;
            }
            progress.allocated += node.directoryBytes;
            if (live && !(i % 32)) update(i, dir, i == 0);
        }
        for (int i = count() - 1; i >= 0; --i) {
            auto &node = nodes[i];
            node.total.merge(node.direct);
            node.total.allocated += node.directoryBytes;
            if (i) {
                auto &parent = nodes[node.parent];
                parent.total.merge(node.total);
                parent.folders += node.folders + 1;
                parent.unreadable += node.unreadable;
                parent.modified = std::max(parent.modified, node.modified);
            }
            std::stable_sort(node.children.begin(), node.children.end(), [&](int a, int b) {
                return nodes[a].total.allocated > nodes[b].total.allocated;
            });
        }
        return true;
    }

    Object summary() {
        const QStringList labels = {"Last 7 days", "1–4 weeks", "1–3 months", "3–6 months",
                                    "6–12 months", "1–2 years", "2–5 years",  "Over 5 years"};
        Array byType, byAge;
        auto names = types.keys();
        std::sort(names.begin(), names.end(), [this](const QString &a, const QString &b) {
            auto x = types.value(a).allocated, y = types.value(b).allocated;
            return x == y ? a < b : x > y;
        });
        for (const auto &name : std::as_const(names))
            byType.append(types.value(name).group(name));
        for (int i = 0; i < labels.size(); ++i)
            byAge.append(ages[i].group(labels[i]));
        return {{"root", folder(0)},
                {"topFiles", largest.sorted()},
                {"types", byType},
                {"ages", byAge},
                {"duplicateLinks", duplicates},
                {"skipped", skipped},
                {"metadataErrors", errors},
                {"incomplete", incomplete},
                {"includedCloud", readCloud},
                {"cloudFolders",
                 int(std::count_if(nodes.begin(), nodes.end(), [](const auto &n) { return n.cloud; }))}};
    }

    void serve() {
        send({{"event", "ready"}, {"summary", summary()}});
        std::string line;
        while (std::getline(std::cin, line)) {
            if (line == "stop" || line == "stop\r") continue;
            auto request = QJsonDocument::fromJson(QByteArray::fromStdString(line)).object();
            auto op = request.value("op").toString();
            if (op == "quit") return;
            const int id = request.value("id").toInt(-1), offset = request.value("offset").toInt();
            const int limit = qBound(1, request.value("limit").toInt(250), 1000);
            SearchTerms query(request.value("query").toString());
            auto reply = [&](Object response) {
                response["token"] = request.value("token");
                send(response);
            };
            if (op == "outline") {
                for (int i = 0; i < count();) {
                    Array batch;
                    while (i < count() && batch.size() < 1024)
                        batch.append(nodes[i++].outline());
                    reply({{"event", "outline"}, {"branches", batch}});
                }
                reply({{"event", "complete"}});
            } else if (op == "files" && id >= 0 && id < count()) {
                Array batch;
                const auto dir = path(id);
                bool incomplete = false;
                bool ok =
                    enumerate(dir, nodes[id], false, readCloud, [&](const DLInfo &f, const QString &name) {
                        if (name.isNull()) {
                            incomplete = true;
                            return;
                        }
                        if (f.directory || f.skipped) return;
                        batch.append(describe(f, dir, name, id, counted(id, name, f)).json());
                        if (batch.size() == 512) {
                            reply({{"event", "files"}, {"files", batch}});
                            batch = Array{};
                        }
                    });
                Object final{{"event", "files"}, {"files", batch}, {"next", -1}};
                if (!ok || incomplete)
                    final["error"] = "Could not read all files. Rescan to update this folder.";
                reply(final);
            } else if (op == "matches" && !query.isEmpty()) {
                int i = offset;
                Ranked results(500, request.value("logical").toBool());
                int found = 0;
                bool hidden = request.value("hidden").toBool(true);
                QElapsedTimer timer;
                timer.start();
                while (i >= 0 && i < count() && (i == offset || timer.elapsed() < 120)) {
                    if (nodes[i].direct.files || nodes[i].hasLinks) {
                        const auto dir = path(i);
                        enumerate(dir, nodes[i], false, readCloud, [&](const DLInfo &f, const QString &name) {
                            if (!name.isNull() && !f.directory && !f.skipped && (hidden || !f.hidden) &&
                                query.matches(name)) {
                                results.offer(f, dir, name, i, counted(i, name, f));
                                ++found;
                            }
                        });
                    }
                    ++i;
                }
                reply({{"event", "matches"},
                       {"files", results.sorted()},
                       {"count", found},
                       {"next", i < 0 || i >= count() ? -1 : i}});
            } else if (op == "list" && offset >= 0 && id < count() && (id >= 0 || !request.contains("id"))) {
                int index = qMax(0, id);
                Array rows;
                const auto &children = nodes[index].children;
                for (int j = offset; j < children.size() && rows.size() < limit; ++j)
                    rows.append(folder(children[j]));
                reply({{"event", "list"}, {"folder", folder(index)}, {"rows", rows}});
            } else if (op == "find" && !query.isEmpty()) {
                Array rows;
                for (int i = 1; i < count() && rows.size() < limit; ++i)
                    if (query.matches(nodes[i].name)) rows.append(folder(i));
                reply({{"event", "find"}, {"rows", rows}});
            } else
                reply({{"event", "error"}, {"error", "Invalid operation, folder ID or query."}});
        }
    }
};
int usage(bool help = false) {
    writeBytes("Usage: disklens-scan [--json | --serve] [--cloud] [--top 0...2000] [--] FOLDER\n",
               help ? stdout : stderr);
    return help ? 0 : 2;
}
} // namespace

int main(int argc, char **argv) {
    QCoreApplication app(argc, argv);
    const auto args = app.arguments();
    bool options = true, live = false, cloud = false;
    int top = 100;
    QString mode, path;
    for (int i = 1; i < args.size(); ++i) {
        const auto &arg = args[i];
        if (options && arg == "--") {
            options = false;
            continue;
        }
        if (options && arg.startsWith('-')) {
            if (arg == "-h" || arg == "--help") return usage(true);
            if (arg == "--live")
                live = true;
            else if (arg == "--cloud")
                cloud = true;
            else if (arg == "--top" && i + 1 < args.size()) {
                bool ok = false;
                top = args[++i].toInt(&ok);
                if (!ok || top < 0 || top > 2000) return usage();
            } else if ((arg == "--json" || arg == "--serve") && mode.isEmpty())
                mode = arg;
            else
                return usage();
        } else if (path.isNull())
            path = arg;
        else
            return usage();
    }
    if (path.isEmpty()) return usage();
    Scan scan(top, cloud);
    if (!scan.walk(path, live && mode == "--serve")) {
        writeBytes(
            "DiskLens: Choose a readable local folder. Links and offline folders cannot be scan roots.\n",
            stderr);
        return 1;
    }
    if (mode == "--serve")
        scan.serve();
    else if (mode == "--json")
        send(scan.summary());
    else {
        auto report = scan.summary();
        auto r = report.value("root").toObject();
        auto number = [](const Object &o, const QString &key) {
            return QString::number(o.value(key).toInteger());
        };
        QString text = r.value("path").toString() + "\n" + number(r, "allocated") + " bytes on disk, " +
                       number(r, "size") + " logical bytes, " + number(r, "files") + " files, " +
                       number(r, "folders") + " folders\n" + number(report, "duplicateLinks") +
                       " duplicate links, " + number(report, "skipped") + " skipped, " +
                       number(r, "unreadable") + " unreadable folders, " + number(report, "metadataErrors") +
                       " metadata errors\n";
        for (auto entry : report.value("topFiles").toArray()) {
            auto file = entry.toObject();
            text += number(file, "allocated") + "\t" + file.value("path").toString() + "\n";
        }
        writeBytes(text.toUtf8());
    }
    return 0;
}
