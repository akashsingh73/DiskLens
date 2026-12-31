#pragma once
#include <QtCore>
#include <atomic>

namespace Catalog {
struct Source {
    QString id, name, place, project, device, volume, base, key, path, origin;
    qint64 capacity = 0, scanned = 0, gaps = 0;
    bool online = false;
    bool managed() const {
        return origin == "remote:login:drive" || origin == "remote:login:onedrive" ||
               origin == "remote:login:dropbox" || origin == "remote:login:s3";
    }
    bool remote() const { return origin.startsWith("remote:"); }
};
enum class Action { Read, Add, Edit, Index, Scan, Verify, Forget, Export, Import, Login, CSV };
enum class Page { Overview, Files, Footprint, Duplicates, Protection, History };
struct Request {
    QString dbPath, scope, text, archive, folder, ext;
    Action action = Action::Read;
    Page page = Page::Footprint;
    int offset = 0, sort = 0, verifyMode = 0, minAgeDays = 0;
    qint64 minSize = 0;
    Source source;
    std::shared_ptr<QTemporaryDir> stage;
    qint64 started = 0;
    int gaps = 0;
};
struct Progress {
    std::atomic_bool stop{false};
    std::atomic<qint64> files{0};
    void check() const {
        if (stop)
            throw QString("Stopped. Completed work is saved.");
    }
};
struct Result {
    QString error, focus;
    QString savedSource, savedFolder;
    qint64 matches = 0;
    QList<Source> sources;
    QList<QVariantList> rows;
    qint64 disk = 0, logical = 0, files = 0, skipped = 0;
    qint64 checked = 0, distinct = 0, extra = 0, multiple = 0;
    qint64 uncertain = 0, exposed = 0, protectedBytes = 0;
    bool more = false;
};
constexpr int pageSize = 200;
bool hasSavedSources(const QString &dbPath);
Result run(const Request &, Progress &);
} // namespace Catalog
