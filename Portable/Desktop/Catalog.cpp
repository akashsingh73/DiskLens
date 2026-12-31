#include "Catalog.h"
#include "../Native/Identity.hpp"
#include <QtSql>
#include <memory>

static void catalogResources() { Q_INIT_RESOURCE(catalog_sql); }

namespace Catalog {
namespace {
QString object(const DLInfo &info) {
    return QString::number(info.file_high) + "-" + QString::number(info.file_low) + "-" +
           QString::number(info.created);
}
QString child(const QString &root, const QString &rel) {
    return rel.isEmpty() ? root : root + (root.endsWith('/') ? "" : "/") + rel;
}
QString volumeId(const QStorageInfo &storage, const DLInfo &info) {
#ifdef Q_OS_WIN
    Q_UNUSED(storage);
    return "win:" + QString::number(info.device);
#else
    const auto device = QFileInfo(QString::fromUtf8(storage.device())).canonicalFilePath();
    QDir uuids("/dev/disk/by-uuid");
    for (const auto &uuid : uuids.entryInfoList(QDir::Files | QDir::System | QDir::NoDotAndDotDot)) {
        if (!device.isEmpty() && uuid.canonicalFilePath() == device)
            return "linux:" + uuid.fileName();
    }
    return "mount:" + QString::fromUtf8(storage.device()) + ":" + QString::number(info.device);
#endif
}
using Directory = std::unique_ptr<DLDirectory, decltype(&dl_close)>;
Source inspect(Source s, QString path) {
    auto canonical = QFileInfo(path).canonicalFilePath();
    DLInfo info{};
    Directory dir(dl_scan_open(path.toUtf8().constData(), &info, 0), dl_close);
    if (!dir || canonical.isEmpty() || info.cloud || info.skipped || info.symlink)
        throw QString("Choose an available folder. Cloud-only roots are skipped.");
    QStorageInfo volume(canonical);
    if (!volume.isValid() || !volume.isReady())
        throw QString("Volume is unavailable.");
    s.path = canonical;
    s.base = QDir(volume.rootPath()).relativeFilePath(canonical);
    if (s.base == ".")
        s.base = "";
    s.key = object(info);
    s.volume = volumeId(volume, info);
    s.capacity = qMax<qint64>(0, volume.bytesTotal());
    s.online = true;
    return s;
}

using Mounts = QMultiHash<QString, QString>;
Mounts mounts() {
    Mounts roots;
    for (const auto &v : QStorageInfo::mountedVolumes()) {
        if (!v.isValid() || !v.isReady() || v.bytesTotal() <= 0)
            continue;
        DLInfo info{};
        if (dl_inspect(v.rootPath().toUtf8().constData(), &info))
            roots.insert(volumeId(v, info), v.rootPath());
    }
    return roots;
}
void resolve(Source &s, const Mounts &roots) {
    if (!s.origin.isEmpty())
        return;
    QStringList paths{s.path};
    if (s.volume.startsWith("win:") || s.volume.startsWith("linux:")) {
        for (const auto &root : roots.values(s.volume))
            paths << child(root, s.base);
    }
    paths.removeDuplicates();
    QList<Source> matches;
    for (const auto &path : paths) {
        try {
            auto found = inspect(s, path);
            if (s.key == found.key && found.volume == s.volume)
                matches << found;
        } catch (const QString &) {
        }
    }
    if (matches.size() == 1)
        s = matches.first();
}

class Connection {
    const QString key = QUuid::createUuid().toString();

  public:
    QSqlDatabase db = QSqlDatabase::addDatabase("QSQLITE", key);
    ~Connection() {
        db.close();
        db = QSqlDatabase();
        QSqlDatabase::removeDatabase(key);
    }
    QSqlQuery query(const QString &sql, const QVariantList &args = {}, bool streaming = false) {
        QSqlQuery q(db);
        q.setForwardOnly(streaming);
        if (!q.prepare(sql))
            throw q.lastError().text();
        for (auto arg : args) {
            if (arg.metaType().id() == QMetaType::QString && arg.toString().isNull())
                arg = QStringLiteral("");
            q.addBindValue(arg);
        }
        if (!q.exec())
            throw q.lastError().text();
        return q;
    }
    void script(QString name) {
        QFile f(":/Library/" + name + ".sql");
        if (!f.open(QIODevice::ReadOnly))
            throw QString("Missing library resource %1").arg(name);
        for (auto sql : QString::fromUtf8(f.readAll()).split(';'))
            if (!sql.trimmed().isEmpty())
                query(sql);
    }
    static QString reportQuery(const QString &name, const QString &scope) {
        QFile f(":/Library/reports.sql");
        if (!f.open(QIODevice::ReadOnly))
            throw QString("Missing library resource reports.sql");
        const auto marker = "-- @" + name;
        bool capturing = false;
        QStringList collected;
        for (const auto &line : QString::fromUtf8(f.readAll()).split('\n')) {
            const auto trimmed = line.trimmed();
            if (trimmed.startsWith("-- @")) {
                if (capturing)
                    break;
                capturing = trimmed == marker;
                continue;
            }
            if (capturing && !trimmed.startsWith("--"))
                collected << line;
        }
        auto sql = collected.join('\n').trimmed();
        if (sql.endsWith(';'))
            sql.chop(1);
        if (sql.isEmpty())
            throw QString("Missing report query %1 in reports.sql").arg(name);
        return sql.replace("{{SCOPE}}", scope);
    }
    void open(const QString &path) {
        static const auto loaded = [] {
            catalogResources();
            return true;
        }();
        Q_UNUSED(loaded);
        QDir().mkpath(QFileInfo(path).absolutePath());
        db.setDatabaseName(path);
        db.setConnectOptions("QSQLITE_BUSY_TIMEOUT=4500");
        if (!db.open())
            throw db.lastError().text();
        query("PRAGMA foreign_keys=ON");
        query("PRAGMA temp_store=FILE");
        auto v = query("PRAGMA user_version");
        if (!v.next())
            throw QString("Cannot read the library version.");
        auto version = v.value(0).toInt();
        v.finish();
        if (version > 2)
            throw QString("Update DiskLens to open this library.");
        if (!version) {
            query("PRAGMA journal_mode=WAL");
            query("BEGIN IMMEDIATE");
            script("schema");
            query("COMMIT");
        } else if (version == 1) {
            query("BEGIN IMMEDIATE");
            script("migrate_v2");
            query("COMMIT");
        }
        // Enable FTS5 trigram search when platform SQLite includes FTS5; fall back silently otherwise.
        try {
            auto ftsCheck = query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='paths'");
            const bool hadFts = ftsCheck.next();
            ftsCheck.finish();
            if (!hadFts) {
                query("CREATE VIRTUAL TABLE paths USING fts5(path, content=entries, content_rowid=rowid, tokenize='trigram')");
                query("CREATE TRIGGER IF NOT EXISTS remember_path AFTER INSERT ON entries BEGIN "
                      "INSERT INTO paths(rowid,path) VALUES(new.rowid,new.path); END");
                query("CREATE TRIGGER IF NOT EXISTS forget_path AFTER DELETE ON entries BEGIN "
                      "INSERT INTO paths(paths,rowid,path) VALUES('delete',old.rowid,old.path); END");
                query("INSERT INTO paths(paths) VALUES('rebuild')");
            }
            ftsReady = true;
        } catch (...) {
            ftsReady = false;
        }
    }
    bool ftsReady = false;
    QList<Source> sources() {
        QList<Source> list;
        auto q =
            query("SELECT id,name,place,project,device,volume,base,identity,path,origin,capacity,scanned,gaps "
                  "FROM sources ORDER BY name");
        while (q.next()) {
            auto string = [&](int i) { return q.value(i).toString(); };
            list << Source{string(0),
                           string(1),
                           string(2),
                           string(3),
                           string(4),
                           string(5),
                           string(6),
                           string(7),
                           string(8),
                           string(9),
                           q.value(10).toLongLong(),
                           q.value(11).toLongLong(),
                           q.value(12).toLongLong()};
        }
        return list;
    }
    void insertRoot(const Source &s) {
        query("INSERT INTO sources(id,name,volume,base,identity,path,capacity,origin,device) VALUES(?,?,?,?,?,?,?,?,?)",
              {s.id, s.name, s.volume, s.base, s.key, s.path, s.capacity, s.origin, s.device});
    }
    void save(Source &s, bool adding) {
        if (adding) {
            if (!s.remote())
                s = inspect(s, s.path);
            s.id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        }
        query("BEGIN IMMEDIATE");
        if (adding) {
            for (const auto &other : sources()) {
                if (other.volume != s.volume)
                    continue;
                if (s.key == other.key || s.base.isEmpty() || other.base.isEmpty() || s.base == other.base ||
                    s.base.startsWith(other.base + "/") || other.base.startsWith(s.base + "/"))
                    throw QString("Overlaps %1. Refresh it instead.").arg(other.name);
                if (s.device.isEmpty())
                    s.device = other.device;
            }
            insertRoot(s);
        }
        query("UPDATE sources SET name=?,place=?,project=? WHERE id=?", {s.name, s.place, s.project, s.id});
        query("UPDATE sources SET device=? WHERE volume=?", {s.device.trimmed().toUpper(), s.volume});
        query("COMMIT");
    }
};

QString helperPath() {
    QString path = QCoreApplication::applicationDirPath() + "/disklens-cloud";
#ifdef Q_OS_WIN
    path += ".exe";
#endif
    if (!QFileInfo(path).isExecutable())
        throw QString("This build is missing the DiskLens cloud connector.");
    return path;
}
void checkCloud(const QProcess &p) {
    if (p.exitStatus() != QProcess::NormalExit)
        throw QString("Cloud connector stopped.");
    switch (p.exitCode()) {
    case 0:
        return;
    case 2:
        throw QString("Sign-in was cancelled or failed. Retry Add Cloud. If Google blocks the shared client, use "
                      "a Google desktop client file.");
    case 3:
        throw QString("Unable to access your login credential store. Unlock your keyring and try again.");
    case 4:
        throw QString(
            "Access to the drive is unavailable. Sign in again with Add Cloud. The last inventory is intact.");
    case 6:
        throw QString("Choose a Google Desktop app OAuth JSON file.");
    case 8:
        throw QString("The provider rejected the client or access grant. For Google Drive, import your own "
                      "desktop client JSON or check your OAuth test users.");
    default:
        throw QString("Could not finish listing the account. Check the connection and refresh it.");
    }
}
QByteArray connector(const QStringList &args, Progress &progress) {
    QProcess p;
    p.setStandardErrorFile(QProcess::nullDevice());
    p.setStandardInputFile(QProcess::nullDevice());
    p.start(helperPath(), args);
    if (!p.waitForStarted())
        throw QString("The cloud connector could not start.");
    QByteArray output;
    while (p.state() != QProcess::NotRunning || p.bytesAvailable() > 0) {
        if (progress.stop) {
            p.kill();
            p.waitForFinished();
            progress.check();
        }
        p.waitForReadyRead(150);
        output.append(p.readAllStandardOutput());
        if (output.size() > 64 * 1024 * 1024) {
            p.kill();
            p.waitForFinished();
            throw QString("Cloud connector response was unexpectedly large.");
        }
    }
    p.waitForFinished();
    output.append(p.readAllStandardOutput());
    checkCloud(p);
    return output;
}
Source login(Connection &db, const Request &request, Progress &progress) {
    auto provider = request.source.origin;
    if (provider != "drive" && provider != "onedrive" && provider != "dropbox")
        throw QString("Unknown provider.");
    QStringList args{"login", provider};
    if (provider == "drive" && !request.archive.isEmpty())
        args << request.archive;
    const auto account = QJsonDocument::fromJson(connector(args, progress)).object();
    Source s;
    s.key = account["id"].toString();
    auto label = account["name"].toString();
    if (account["provider"].toString() != provider || label.isEmpty() ||
        !QRegularExpression("^[0-9a-f]{64}$").match(s.key).hasMatch())
        throw QString("The account could not be identified.");
    s.volume = "account:" + provider + ":" + s.key;
    s.origin = "remote:login:" + provider;
    const QString display = provider == "drive" ? QString("Google Drive")
                                                : (provider == "dropbox" ? QString("Dropbox") : QString("OneDrive"));
    s.name = display + " · " + label;
    s.path = s.name + ":";
    for (const auto &other : db.sources()) {
        if (s.volume != other.volume)
            continue;
        if (other.origin != s.origin || other.key != s.key)
            throw QString("Remove the imported snapshot of this account before signing in.");
        return other;
    }
    db.save(s, true);
    return s;
}

class Capture {
    Connection &c;
    QSqlQuery add;
    Progress &progress;
    int gaps = 0;
    qint64 started = 0;
    static bool contains(const QString &base, const QString &path) {
#ifdef Q_OS_WIN
        constexpr auto mode = Qt::CaseInsensitive;
#else
        constexpr auto mode = Qt::CaseSensitive;
#endif
        return base.isEmpty() || !base.compare(path, mode) || path.startsWith(base + "/", mode);
    }
    static QString below(const QString &base, const QString &path) {
        return base.isEmpty() ? path : path.mid(base.size() + 1);
    }
    static QList<Source> related(const Source &root, const QList<Source> &all) {
        QList<Source> result;
        for (const auto &s : all)
            if (s.volume == root.volume &&
                (s.key == root.key || contains(s.base, root.base) || contains(root.base, s.base)))
                result << s;
        std::sort(result.begin(), result.end(), [](const Source &a, const Source &b) {
            return a.base.size() != b.base.size() ? a.base.size() > b.base.size() : a.id < b.id;
        });
        return result;
    }
    static void validate(const Source &s) {
        auto current = inspect({}, s.path);
        if (s.key != current.key || s.volume != current.volume || s.base != current.base)
            throw QString("The drive or folder changed. Your previous inventory is intact.");
    }
    // Import the exact metadata observed by either live scanner. The directory
    // and its file belong to this request until publication or cancellation.
    void recorded(const Source &root, const Request &request, const QString &folder) {
        const QString invalid = "Incomplete scan records. Rescan to update Library.";
        if (!request.stage || !request.stage->isValid()) throw invalid;
        QFile file(request.stage->filePath("entries"));
        if (!file.open(QIODevice::ReadOnly)) throw invalid;
        auto home = QFileInfo(c.db.databaseName()).absolutePath();
        if (contains(home, root.path)) throw QString("The catalogue cannot index itself.");
        auto excluded = contains(root.path, home) ? QDir(root.path).relativeFilePath(home) : QString();
        bool first = true;
        gaps = request.gaps;
        for (;;) {
            progress.check();
            quint32 length = 0;
            if (file.read(reinterpret_cast<char *>(&length), sizeof(length)) != sizeof(length)) throw invalid;
            if (length == UINT32_MAX) {
                if (first || !file.atEnd()) throw invalid;
                break;
            }
            DLInfo f{};
            if (length > 1024 * 1024 || file.read(reinterpret_cast<char *>(&f), sizeof(f)) != sizeof(f))
                throw invalid;
            auto bytes = file.read(length);
            if (bytes.size() != length || !bytes.isValidUtf8() || bytes.contains('\0')) throw invalid;
            auto path = QString::fromUtf8(bytes);
            if (first) {
                DLInfo live{};
                Directory current(dl_scan_open(root.path.toUtf8().constData(), &live, 0), dl_close);
                if (!current || !path.isEmpty() || !f.directory || object(f) != root.key ||
                    f.device != live.device || f.mount_id != live.mount_id)
                    throw QString("The scanned folder changed. Previous inventory retained.");
                first = false;
            } else if (path.isEmpty() || path.startsWith('/') || QDir::cleanPath(path) != path ||
                       path == ".." || path.startsWith("../")) throw invalid;
            if (!excluded.isEmpty() && contains(excluded, path)) continue;
            auto relative = folder.isEmpty() ? path : child(folder, path);
            int kind = f.directory ? (f.cloud ? 3 : 1) : f.symlink ? 4 : f.cloud ? 2 : 0;
            stage(relative, object(f), kind, f.size, f.allocated, f.modified, QString::number(f.change),
                  kind == 0 && f.links > 1);
        }
    }
    void stage(const QString &rel, const QString &original, int kind, qint64 size, qint64 disk, qint64 modified,
               const QString &stamp, bool multi) {
        const auto section =
            rel.contains('/') || kind == 1 || kind == 3 ? rel.section('/', 0, 0) : QStringLiteral("");
        int index = 0;
        for (auto v : QVariantList{rel, section, original, kind, size, disk, modified, stamp, int(multi)}) {
            if (v.metaType().id() == QMetaType::QString && v.toString().isNull())
                v = QStringLiteral("");
            add.bindValue(index++, v);
        }
        if (!add.exec())
            throw add.lastError().text();
        if (kind == 0 || kind == 2)
            ++progress.files;
    }
    void local(const Source &s) {
        struct Folder {
            QString path, key;
        };
        QList<Folder> queue{{"", s.key}};
        QSet<QString> seen{s.key};
        const auto home = QFileInfo(c.db.databaseName()).absolutePath();
        while (!queue.isEmpty()) {
            progress.check();
            auto current = queue.takeLast();
            auto full = child(s.path, current.path);
            DLInfo parent{};
            Directory dir(dl_scan_open(full.toUtf8().constData(), &parent, 0), dl_close);
            if (!dir || parent.cloud || object(parent) != current.key) {
                if (current.path.isEmpty())
                    throw QString("Source changed during indexing.");
                ++gaps;
                continue;
            }
            if (current.path.isEmpty())
                stage("", s.key, 1, 0, parent.allocated, parent.modified, QString::number(parent.change), false);
            for (;;) {
                progress.check();
                DLInfo f{};
                const char *raw = nullptr;
                int result = dl_next(dir.get(), &f, &raw);
                if (!result)
                    break;
                if (result < 0) {
                    ++gaps;
                    break;
                }
                if (result != 1 || f.skipped || parent.device != f.device || parent.mount_id != f.mount_id ||
                    !QByteArrayView(raw).isValidUtf8()) {
                    ++gaps;
                    continue;
                }
                if (f.special)
                    continue;
                const auto name = QString::fromUtf8(raw);
                if (child(full, name) == home)
                    continue;
                auto rel = child(current.path, name);
                if (current.path.isEmpty())
                    rel = name;
                const int kind = f.directory ? (f.cloud ? 3 : 1) : f.symlink ? 4 : f.cloud ? 2 : 0;
                stage(rel, object(f), kind, f.size, f.allocated, f.modified, QString::number(f.change),
                      kind == 0 && f.links > 1);
                if (kind == 3)
                    ++gaps;
                if (kind == 1) {
                    const auto id = object(f);
                    if (seen.contains(id)) {
                        ++gaps;
                        continue;
                    }
                    seen.insert(id);
                    queue.append(Folder{rel, id});
                }
            }
        }
        const auto end = inspect(s, s.path);
        if (end.key != s.key || end.volume != s.volume)
            throw QString("Source disconnected. Previous index retained.");
    }
    void cloud(const Source &s) {
        QProcess p;
        p.setStandardErrorFile(QProcess::nullDevice());
        p.setStandardInputFile(QProcess::nullDevice());
        if (s.managed())
            p.start(helperPath(), {"list", s.key});
        else {
            auto exe = QStandardPaths::findExecutable("rclone");
            if (exe.isEmpty())
                throw QString("Install rclone and connect a remote with rclone config.");
            p.start(exe,
                    {"lsjson", "--recursive", "--no-mimetype", "--ask-password=false", "--retries", "1", s.path});
        }
        if (!p.waitForStarted())
            throw QString("Unable to start the cloud connector.");
        bool start = false, end = false;
        while (p.state() != QProcess::NotRunning || p.bytesAvailable()) {
            progress.check();
            if (!p.canReadLine() && p.state() != QProcess::NotRunning) {
                p.waitForReadyRead(120);
                if (p.bytesAvailable() > 8388608 && !p.canReadLine())
                    throw QString("Cloud record too long.");
                continue;
            }
            auto line = p.readLine().trimmed();
            if (line.isEmpty())
                continue;
            if (line == "[" && !start) {
                start = true;
                continue;
            }
            if (line == "]" && start && !end) {
                end = true;
                continue;
            }
            if (line.endsWith(','))
                line.chop(1);
            auto obj = QJsonDocument::fromJson(line).object();
            if (!start || end || obj["Path"].toString().isEmpty() || !obj["IsDir"].isBool())
                throw QString("Invalid remote listing.");
            auto stamp = obj["ModTime"].toString();
            auto time = QDateTime::fromString(stamp, Qt::ISODateWithMs);
            stage(obj["Path"].toString(), obj["ID"].toString(), obj["IsDir"].toBool() ? 3 : 2,
                  qMax<qint64>(0, obj["Size"].toInteger()), 0, time.toSecsSinceEpoch(), stamp, false);
        }
        if (s.managed())
            checkCloud(p);
        if (!end || p.exitStatus() != QProcess::NormalExit || p.exitCode() != 0)
            throw QString("rclone could not list the remote. Check its configuration and connection.");
    }

  public:
    Capture(Connection &db, Progress &flag) : c(db), add(db.db), progress(flag) {}
    void publish(const Source &s, const QString &folder, const QString &branch) {
        progress.check();
        c.query("UPDATE scope SET folder=?,branch=?", {folder, branch});
        auto update = c.query("UPDATE sources SET path=?,capacity=? WHERE id=? AND scanned=? AND identity=?",
                              {s.path, s.capacity, s.id, s.scanned, s.key});
        if (update.numRowsAffected() != 1)
            throw QString("Another window updated the source. Refresh and try again.");
        c.query("INSERT INTO target VALUES(?,?,?,?)",
                {s.id, s.volume, qMax(s.scanned + 1, started ? started : QDateTime::currentMSecsSinceEpoch()), gaps});
        c.script("publish");
    }
    void run(Source s, const Request *scan = nullptr, Result *saved = nullptr) {
        const auto all = c.sources();
        const auto root = scan ? inspect({}, s.path) : s;
        const auto known = related(root, all);
        bool adding = false;
        QString folder;
        if (scan) {
            started = scan->started;
            s = root;
            s.name = QFileInfo(s.path).fileName();
            if (s.name.isEmpty()) s.name = s.path;
            for (const auto &other : all)
                if (other.volume == s.volume) s.device = other.device;
            auto roots = mounts();
            if (roots.count(root.volume) > 1 && !root.volume.startsWith("mount:"))
                throw QString("Multiple disks have this volume ID. Check the connected drives.");
            for (auto other : known) {
                if (!other.origin.isEmpty())
                    throw QString("This folder overlaps an imported inventory. Review your saved sources.");
                if (scan->started && other.scanned > scan->started)
                    throw QString("A newer update was saved. Rescan to refresh Library.");
                if (s.id.isEmpty() && contains(other.base, root.base)) {
                    resolve(other, roots);
                    if (!other.online || (other.base == root.base && other.key != root.key))
                        throw QString("The saved source has changed identity. Check it in Library.");
                    s = other;
                    folder = below(s.base, root.base);
                } else if (other.key == root.key)
                    throw QString("This folder moved. Check its previous location in Library.");
            }
            adding = s.id.isEmpty();
            if (adding) s.id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        }
        c.script("stage");
        c.query("BEGIN");
        if (!add.prepare("INSERT INTO incoming VALUES(?,?,?,?,?,?,?,?,?,NULL,NULL)"))
            throw add.lastError().text();
        if (scan)
            recorded(root, *scan, folder);
        else if (s.remote())
            cloud(s);
        else
            local(s);
        add.finish();
        c.query("COMMIT");
        progress.check();
        QList<Source> branches;
        if (!s.remote()) {
            validate(root);
            if (!folder.isEmpty()) validate(s);
            for (auto other : known) {
                if (other.id == s.id || !contains(root.base, other.base)) continue;
                auto path = below(s.base, other.base);
                other.path = child(s.path, path);
                other.capacity = s.capacity;
                auto present = c.query("SELECT kind FROM incoming WHERE path=?", {path});
                if (!present.next()) { ++gaps; continue; }
                validate(other);
                branches << other;
            }
        }
        c.query("BEGIN IMMEDIATE");
        const auto current = related(root, c.sources());
        if (current.size() != known.size() || !std::equal(current.begin(), current.end(), known.begin(),
                [](const Source &a, const Source &b) {
                    return a.id == b.id && a.key == b.key && a.base == b.base && a.scanned == b.scanned;
                }))
            throw QString("Another window updated the source. Rescan to refresh Library.");
        if (adding) c.insertRoot(s);
        for (const auto &branch : branches) publish(branch, {}, below(s.base, branch.base));
        publish(s, folder, {});
        c.script("summarize");
        progress.check();
        c.query("COMMIT");
        if (saved) {
            saved->savedSource = s.id;
            saved->savedFolder = folder;
        }
    }
};

int verify(Connection &c, const Source &s, int mode, Progress &progress) {
    qint64 cursor = 0;
    int skipped = 0;
    const bool candidatesOnly = mode == 0;
    const bool recheck = mode == 2;
    const QString filter = candidatesOnly
                               ? "AND EXISTS (SELECT 1 FROM entries x WHERE x.size=o.size AND x.kind=0 AND "
                                 "x.fresh=1 AND x.owner=1 AND x.rowid<>o.eid) "
                               : "";
    const QString sql = QString("SELECT eid,path,original,size,modified,stamp FROM owners o "
                                "WHERE source=? AND eid>? AND kind=0 AND fresh=1 AND size>0 %1 %2"
                                "ORDER BY eid LIMIT 128")
                            .arg(recheck ? "" : "AND hash IS NULL ", filter);
    for (;;) {
        progress.check();
        auto files = c.query(sql, {s.id, cursor});
        QList<QVariantList> batch;
        while (files.next()) {
            QVariantList row;
            for (int i = 0; i < 6; ++i)
                row << files.value(i);
            batch << row;
        }
        files.finish();
        if (batch.isEmpty())
            break;
        for (const auto &row : batch) {
            progress.check();
            cursor = row[0].toLongLong();
            const auto path = child(s.path, row[1].toString());
            auto same = [&]() {
                DLInfo f{};
                return dl_inspect(path.toUtf8().constData(), &f) && !f.directory && !f.special && !f.skipped &&
                       !f.symlink && !f.cloud && object(f) == row[2].toString() && f.size == row[3].toLongLong() &&
                       f.modified == row[4].toLongLong() && QString::number(f.change) == row[5].toString() &&
                       QFileInfo(path).canonicalFilePath() == path;
            };
            QFile file(path);
            if (!same() || !file.open(QIODevice::ReadOnly) || !same()) {
                ++skipped;
                continue;
            }
            QCryptographicHash hash(QCryptographicHash::Sha256);
            qint64 count = 0;
            while (count < row[3].toLongLong()) {
                progress.check();
                auto bytes = file.read(1 << 20);
                if (bytes.isEmpty())
                    break;
                hash.addData(bytes);
                count += bytes.size();
            }
            if (count != row[3].toLongLong() || !same()) {
                ++skipped;
                continue;
            }
            c.query("UPDATE entries SET hash=?,checked=? WHERE rowid=? AND source=? AND path=? AND stamp=? "
                    "AND fresh=1 AND EXISTS(SELECT 1 FROM sources WHERE id=? AND scanned=?)",
                    {QString::fromLatin1(hash.result().toBase64()), QDateTime::currentSecsSinceEpoch(), cursor,
                     s.id, row[1], row[5], s.id, s.scanned});
            ++progress.files;
        }
    }
    return skipped;
}

// Version 1 is a header, one JSON record per fresh entry and a checksum trailer.
// Imports never become local paths or executable remote configurations.
void exportIndex(Connection &c, const Source &s, const QString &path, Progress &progress) {
    if (!s.scanned)
        throw QString("Index this source before exporting.");
    c.query("BEGIN");
    auto current = c.query("SELECT scanned FROM sources WHERE id=?", {s.id});
    if (!current.next() || current.value(0).toLongLong() != s.scanned)
        throw QString("Refresh the source and try again.");
    QSaveFile out(path);
    if (!out.open(QIODevice::WriteOnly))
        throw out.errorString();
    QCryptographicHash hash(QCryptographicHash::Sha256);
    auto write = [&](QJsonObject record) {
        auto bytes = QJsonDocument(record).toJson(QJsonDocument::Compact) + "\n";
        hash.addData(bytes);
        if (out.write(bytes) != bytes.size())
            throw out.errorString();
    };
    auto titles = c.query("SELECT section,title FROM labels WHERE source=?", {s.id});
    QJsonObject labels;
    while (titles.next())
        labels[titles.value(0).toString()] = titles.value(1).toString();
    write({{"format", 1},
           {"id", s.id},
           {"name", s.name},
           {"place", s.place},
           {"project", s.project},
           {"volume", s.volume},
           {"base", s.base},
           {"identity", s.key},
           {"path", s.path},
           {"scanned", s.scanned},
           {"capacity", s.capacity},
           {"gaps", s.gaps},
           {"labels", labels}});
    auto files = c.query("SELECT path,original,kind,size,disk,modified,stamp,multi,hash,checked FROM entries "
                         "WHERE source=? AND fresh=1 ORDER BY path",
                         {s.id});
    const auto fields = files.record();
    qint64 count = 0;
    while (files.next()) {
        progress.check();
        QJsonObject r;
        for (int i = 0; i < fields.count(); ++i)
            if (!files.isNull(i))
                r[fields.fieldName(i)] = QJsonValue::fromVariant(files.value(i));
        write(r);
        ++count;
        ++progress.files;
    }
    if (files.lastError().isValid())
        throw files.lastError().text();
    auto end = QByteArray("END ") + QByteArray::number(count) + " " + hash.result().toBase64() + "\n";
    if (out.write(end) != end.size() || !out.commit())
        throw out.errorString();
    c.query("COMMIT");
}
void importIndex(Connection &c, const QString &path, Progress &progress) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        throw file.errorString();
    const QString invalid = "Incomplete or invalid DiskLens inventory.";
    QCryptographicHash hash(QCryptographicHash::Sha256);
    const auto first = file.readLine(8388608);
    if (first.startsWith("DISKLENS-ENC-1"))
        throw QString("This inventory is encrypted. Import it on macOS or re-export without a passphrase.");
    hash.addData(first);
    auto header = QJsonDocument::fromJson(first).object();
    auto id = header["id"].toString();
    auto volume = header["volume"].toString();
    auto stamp = header["scanned"].toInteger();
    auto key = header["identity"].toString();
    if (header["format"].toInt() != 1 || QUuid(id).isNull() || volume.isEmpty() || stamp <= 0 ||
        stamp > 253402300799000LL || header["name"].toString().isEmpty() || header["capacity"].toInteger(-1) < 0 ||
        header["gaps"].toInteger(-1) < 0)
        throw invalid;
    c.script("stage");
    c.query("BEGIN");
    QSqlQuery insert(c.db);
    if (!insert.prepare("INSERT INTO incoming VALUES(?,?,?,?,?,?,?,?,?,?,?)"))
        throw insert.lastError().text();
    qint64 count = 0;
    bool complete = false;
    while (!file.atEnd()) {
        progress.check();
        auto line = file.readLine(8388608);
        if (line.startsWith("END ")) {
            complete = file.atEnd() && line == QByteArray("END ") + QByteArray::number(count) + " " +
                                                   hash.result().toBase64() + "\n";
            break;
        }
        hash.addData(line);
        auto e = QJsonDocument::fromJson(line).object();
        auto rel = e["path"].toString();
        auto kind = e["kind"].toInt(-1);
        auto digest = e["hash"].toString();
        if (!e["path"].isString() || rel.startsWith('/') || rel.split('/').contains("..") ||
            rel.contains(QChar::Null) || kind < 0 || kind > 4 || e["size"].toInteger(-1) < 0 ||
            e["disk"].toInteger(-1) < 0 || e["multi"].toInt(-1) < 0 || e["multi"].toInt() > 1 ||
            !e["original"].isString() || !e["stamp"].isString() ||
            (!digest.isEmpty() && (kind != 0 || QByteArray::fromBase64(digest.toLatin1()).size() != 32 ||
                                   e["checked"].toInteger() <= 0 || e["checked"].toInteger() > 253402300799LL)))
            throw invalid;
        const auto section =
            rel.contains('/') || kind == 1 || kind == 3 ? rel.section('/', 0, 0) : QStringLiteral("");
        int i = 0;
        for (auto value : QVariantList{rel, section, e["original"].toString(), kind, e["size"].toInteger(),
                                       e["disk"].toInteger(), e["modified"].toInteger(), e["stamp"].toString(),
                                       e["multi"].toInt(), digest.isEmpty() ? QVariant() : QVariant(digest),
                                       e["checked"].toVariant()}) {
            if (value.metaType().id() == QMetaType::QString && value.toString().isNull())
                value = QStringLiteral("");
            insert.bindValue(i++, value);
        }
        if (!insert.exec())
            throw insert.lastError().text();
        ++count;
        ++progress.files;
    }
    if (!complete)
        throw invalid;
    insert.finish();
    c.query("COMMIT");
    c.query("BEGIN IMMEDIATE");
    bool found = false;
    QString device = "";
    auto base = header["base"].toString();
    for (auto &other : c.sources()) {
        if (other.id == id) {
            if (other.origin != "snapshot:" + id || other.volume != volume || other.key != key ||
                other.scanned >= stamp)
                throw QString("This source is local or its saved inventory is already current.");
            found = true;
        } else if (other.volume == volume) {
            if (other.key == key || other.base == base || base.isEmpty() || other.base.isEmpty() ||
                other.base.startsWith(base + "/") || base.startsWith(other.base + "/"))
                throw QString("Overlapping inventory.");
            device = other.device;
        }
    }
    if (!found) {
        c.query("INSERT INTO sources(id,name,place,project,device,volume,base,identity,path,capacity,origin) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                {id, header["name"].toString(), header["place"].toString(), header["project"].toString(), device,
                 volume, base, key, header["path"].toString(), header["capacity"].toInteger(), "snapshot:" + id});
        auto labels = header["labels"].toObject();
        for (auto it = labels.begin(); it != labels.end(); ++it)
            c.query("INSERT INTO labels VALUES(?,?,?)", {id, it.key(), it.value().toString()});
    }
    c.query("INSERT INTO target VALUES(?,?,?,?)", {id, volume, stamp, header["gaps"].toInteger()});
    c.script("publish");
    c.script("summarize");
    progress.check();
    c.query("COMMIT");
}

QString csvCell(QString text) {
    if (QString("=+-@").contains(text.trimmed().left(1)) && !text.trimmed().isEmpty())
        text.prepend('\'');
    return "\"" + text.replace("\"", "\"\"") + "\"";
}

void exportCSV(Connection &c, const QString &scope, const QVariantList &args, const QString &order,
               const QString &path, Progress &progress) {
    if (QFileInfo::exists(path))
        throw QString("Choose a new filename for the inventory.");
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        throw file.errorString();
    file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    file.write("Source,Full path,Relative path,Kind,Logical bytes,Allocated bytes,Modified UTC,Indexed "
               "UTC,Status,Project,Location,Physical disk ID,SHA-256 (Base64),Verified UTC,Item ID,Source ID\r\n");
    auto q = c.query("SELECT s.name,s.path,e.path,e.kind,e.size,e.disk,e.modified,s.scanned,e.fresh,"
                     "coalesce(l.title,nullif(s.project,''),nullif(e.section,''),s.name),s.place,s.device,e.hash,"
                     "e.checked,e.original,s.id "
                     "FROM entries e JOIN sources s ON e.source=s.id LEFT JOIN labels l ON l.source=e.source AND "
                     "l.section=e.section "
                     "WHERE e.path<>'' AND " +
                         scope + order,
                     args, true);
    auto iso = [](qint64 seconds) {
        return seconds > 0 ? QDateTime::fromSecsSinceEpoch(seconds).toUTC().toString(Qt::ISODate) : QString();
    };
    while (q.next()) {
        progress.check();
        QStringList fields;
        for (int i = 0; i < 16; ++i)
            fields << q.value(i).toString();
        fields[1] += (fields[1].endsWith(':') || fields[1].endsWith('/') ? "" : "/") + fields[2];
        fields[3] =
            QStringList{"File", "Folder", "Cloud file", "Cloud folder", "Symbolic link"}.value(q.value(3).toInt());
        fields[6] = iso(q.value(6).toLongLong());
        fields[7] = iso(q.value(7).toLongLong() / 1000);
        fields[8] = q.value(8).toBool() ? "Indexed" : "Previously seen";
        fields[13] = iso(q.value(13).toLongLong());
        for (auto &text : fields)
            text = csvCell(text);
        auto line = (fields.join(',') + "\r\n").toUtf8();
        if (file.write(line) != line.size())
            throw file.errorString();
        ++progress.files;
    }
    if (q.lastError().isValid())
        throw q.lastError().text();
    progress.check();
    if (!file.commit())
        throw file.errorString();
}
void report(Connection &c, const Request &request, Result &out, Progress &progress) {
    c.query("BEGIN");
    out.sources = c.sources();
    const auto roots = mounts();
    for (auto &s : out.sources)
        resolve(s, roots);
    QVariantList args;
    auto scope = QString("1");
    if (!request.scope.isEmpty()) {
        scope = request.page == Page::Protection
                    ? "e.source IN (SELECT r.id FROM sources r JOIN sources selected ON selected.id=? "
                      "WHERE r.volume=selected.volume OR (selected.device<>'' AND r.device=selected.device))"
                    : "e.source=?";
        args << request.scope;
    }
    const QString descendants =
        "e.source IN (SELECT child.id FROM sources child JOIN "
        "(SELECT id,volume,CASE WHEN ?='' THEN base WHEN base='' THEN ? ELSE base||'/'||? END AS root "
        "FROM sources WHERE id=? AND origin='') parent ON child.volume=parent.volume "
        "WHERE child.id<>parent.id AND child.origin='' AND (parent.root='' OR child.base=parent.root OR "
        "(child.base>=parent.root||'/' AND child.base<parent.root||'0')))";
    if ((request.page == Page::Files || request.page == Page::Footprint) && !request.scope.isEmpty()) {
        scope = "(e.source=? OR " + descendants + ")";
        args << "" << "" << "" << request.scope;
    }
    auto totals = c.query("SELECT sum(disk),sum(logical),sum(files) FROM sections e WHERE " + scope, args);
    if (totals.next()) {
        out.disk = totals.value(0).toLongLong();
        out.logical = totals.value(1).toLongLong();
        out.files = totals.value(2).toLongLong();
    }
    QString select, order;
    switch (request.page) {
    case Page::Overview:
        // Use saved summaries so opening DiskLens doesn't enumerate the inventory.
        select = "SELECT s.name,s.origin,coalesce(sum(e.files),0),coalesce(sum(e.logical),0),"
                 "coalesce(sum(e.disk),0),s.scanned,s.place,s.id,max(r.id<>s.id) FROM sources s "
                 "JOIN sources r ON r.volume=s.volume AND (r.id=s.id OR "
                 "(s.origin='' AND r.origin='' AND (s.base='' OR (r.base>=s.base||'/' AND r.base<s.base||'0')))) "
                 "LEFT JOIN sections e ON e.source=r.id WHERE ";
        order = " GROUP BY s.id ORDER BY 4 DESC,s.name";
        break;
    case Page::Footprint:
        select = "SELECT e.project,s.name,e.section,e.files,e.disk,e.logical,s.place,s.id "
                 "FROM footprint e JOIN sources s ON e.source=s.id WHERE ";
        order = " ORDER BY e.disk DESC,e.logical DESC,s.name,e.section";
        break;
    case Page::History:
        select =
            "SELECT s.name,e.scanned,e.files,e.disk,e.gaps FROM history e JOIN sources s ON s.id=e.source WHERE ";
        order = " ORDER BY e.scanned DESC,e.rowid DESC";
        break;
    case Page::Files:
        select = "SELECT e.path,s.name,e.size,e.disk,e.kind,e.fresh,s.id,e.modified,e.original,e.hash,e.checked "
                 "FROM entries e "
                 "JOIN sources s ON s.id=e.source WHERE e.path<>'' AND ";
        if (!request.folder.isEmpty()) {
            if (!request.scope.isEmpty()) {
                scope = "((e.source=? AND e.path>=? AND e.path<?) OR " + descendants + ")";
                args = {request.scope, request.folder + "/", request.folder + "0", request.folder,
                        request.folder, request.folder, request.scope};
            } else {
                scope += " AND e.path>=? AND e.path<?";
                args << request.folder + "/" << request.folder + "0";
            }
        }
        order = QStringList{" ORDER BY e.disk DESC,e.rowid",
                            " ORDER BY e.size DESC,e.rowid",
                            " ORDER BY e.path COLLATE NOCASE,e.rowid",
                            " ORDER BY e.modified DESC,e.rowid",
                            " ORDER BY (e.hash IS NULL),e.checked DESC,e.rowid"}
                    .value(request.sort);
        break;
    default: {
        const auto filterSuffix = request.scope.isEmpty() ? QString() : " AND " + scope;
        auto coverage = c.query(Connection::reportQuery("coverage", filterSuffix), args);
        if (coverage.next()) {
            out.distinct = coverage.value(0).toLongLong();
            out.extra = coverage.value(1).toLongLong();
            out.checked = coverage.value(2).toLongLong();
            out.multiple = coverage.value(3).toLongLong();
            out.exposed = coverage.value(4).toLongLong();
            out.protectedBytes = coverage.value(5).toLongLong();
        }
        auto uncertain = c.query(Connection::reportQuery("uncertain", filterSuffix), args);
        if (uncertain.next())
            out.uncertain = uncertain.value(0).toLongLong();
        select = "SELECT e.path,s.name,e.size,c.copies,c.devices,e.checked,s.id FROM owners e "
                 "JOIN sources s ON s.id=e.source LEFT JOIN contents c ON c.hash=e.hash AND c.size=e.size WHERE ";
        scope += request.page == Page::Duplicates ? " AND c.copies>1"
                                                  : " AND e.kind IN(0,2) AND e.size>0 AND coalesce(c.devices,0)<2";
        order = " ORDER BY e.size DESC,e.hash,e.eid";
    }
    }
    if (request.page == Page::Files) {
        if (request.minSize > 0) {
            scope += " AND e.kind IN (0,2) AND e.size>=?";
            args << request.minSize;
        }
        if (request.minAgeDays > 0) {
            const qint64 cutoff = QDateTime::currentSecsSinceEpoch() - qint64(request.minAgeDays) * 86400;
            scope += " AND e.kind IN (0,2) AND e.modified>0 AND e.modified<=?";
            args << cutoff;
        }
        QString cleanExt = request.ext.trimmed().toLower();
        while (cleanExt.startsWith('*') || cleanExt.startsWith('.'))
            cleanExt.remove(0, 1);
        if (!cleanExt.isEmpty()) {
            const QString suffix = "." + cleanExt;
            scope += " AND e.kind IN (0,2) AND lower(substr(e.path,-?))=?";
            args << suffix.size() << suffix;
        }
    }
    if (!request.text.isEmpty() && request.page != Page::History && request.page != Page::Overview) {
        for (const auto &word : request.text.simplified().split(' ', Qt::SkipEmptyParts).mid(0, 12)) {
            if (c.ftsReady && request.page != Page::Footprint && word.size() >= 3 && !word.contains('"')) {
                scope += " AND (e.rowid IN (SELECT rowid FROM paths WHERE paths MATCH ?) OR instr(lower(s.name),lower(?))>0)";
                args << ("\"" + word + "\"") << word;
            } else {
                scope += request.page == Page::Footprint
                             ? " AND instr(lower(e.project||' '||e.section||' '||s.name),lower(?))>0"
                             : " AND instr(lower(e.path||' '||s.name),lower(?))>0";
                args << word;
            }
        }
    }
    if (request.page == Page::Files) {
        auto rows = c.query(
            "SELECT count(*) FROM entries e JOIN sources s ON s.id=e.source WHERE e.path<>'' AND " + scope, args);
        if (rows.next())
            out.matches = rows.value(0).toLongLong();
        if (request.action == Action::CSV)
            exportCSV(c, scope, args, order, request.archive, progress);
    }
    args << pageSize + 1 << request.offset;
    auto q = c.query(select + scope + order + " LIMIT ? OFFSET ?", args);
    while (q.next()) {
        if (out.rows.size() == pageSize) {
            out.more = true;
            break;
        }
        QVariantList row;
        for (int i = 0; i < q.record().count(); ++i)
            row << q.value(i);
        out.rows << row;
    }
}
} // namespace

bool hasSavedSources(const QString &dbPath) {
    if (!QFileInfo::exists(dbPath))
        return false;
    const QString key = QUuid::createUuid().toString();
    bool exists = false;
    {
        auto db = QSqlDatabase::addDatabase("QSQLITE", key);
        db.setDatabaseName(dbPath);
        db.setConnectOptions("QSQLITE_OPEN_READONLY;QSQLITE_BUSY_TIMEOUT=200");
        if (db.open()) {
            QSqlQuery q(db);
            if (q.exec("SELECT EXISTS(SELECT 1 FROM sources)") && q.next())
                exists = q.value(0).toInt() > 0;
            db.close();
        }
    }
    QSqlDatabase::removeDatabase(key);
    return exists;
}

Result run(const Request &request, Progress &progress) {
    Result out;
    try {
        Connection c;
        c.open(request.dbPath);
        Source s = request.source;
        auto view = request;
        if (request.action == Action::Scan)
            Capture(c, progress).run(s, &request, &out);
        if (request.action == Action::Login) {
            s = login(c, request, progress);
            out.focus = view.scope = s.id;
            view.page = Page::Files;
            view.offset = 0;
            view.folder.clear();
            view.text.clear();
            Capture(c, progress).run(s);
        }
        if (request.action == Action::Add || request.action == Action::Edit)
            c.save(s, request.action == Action::Add);
        if (request.action == Action::Add && request.page == Page::Files)
            out.focus = view.scope = s.id;
        if (request.action == Action::Forget) {
            if (s.managed())
                connector({"forget", s.key}, progress);
            c.script("stage");
            c.query("BEGIN IMMEDIATE");
            c.query("INSERT INTO target VALUES(?,?,0,0)", {s.id, s.volume});
            c.query("DELETE FROM sources WHERE id=?", {s.id});
            c.script("summarize");
            c.query("COMMIT");
        }
        if (request.action == Action::Index || request.action == Action::Add || request.action == Action::Verify) {
            s.online = false;
            resolve(s, mounts());
            if (!s.online && !s.remote())
                throw QString("Reconnect this drive. Its saved index is unchanged.");
            if (request.action == Action::Verify) {
                if (!s.online)
                    throw QString("Only local files can be verified.");
                out.skipped = verify(c, s, request.verifyMode, progress);
            } else
                Capture(c, progress).run(s);
        }
        if (request.action == Action::Import)
            importIndex(c, request.archive, progress);
        if (request.action == Action::Export)
            exportIndex(c, s, request.archive, progress);
        report(c, view, out, progress);
    } catch (const QString &message) {
        out.error = message;
    }
    return out;
}
} // namespace Catalog
