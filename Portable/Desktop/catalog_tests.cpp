#include "Catalog.h"
#include "Lens.h"
#include "Window.h"
#ifndef Q_OS_WIN
#include <unistd.h>
#endif
using namespace Catalog;
#define CHECK(condition)                                                                                          \
    do {                                                                                                          \
        if (!(condition)) {                                                                                       \
            qCritical() << "Catalog check failed at line" << __LINE__ << #condition;                              \
            return 1;                                                                                             \
        }                                                                                                         \
    } while (false)
int main(int argc, char **argv) {
    QApplication app(argc, argv);
    QTemporaryDir dir;
    CHECK(dir.isValid());
    const auto live = dir.path() + "/Research";
    CHECK(QDir().mkpath(live + "/Microscopy"));
    QFile data(live + "/Microscopy/specimen.tiff");
    CHECK(data.open(QIODevice::WriteOnly));
    CHECK(data.write("same") == 4);
    data.close();
    CHECK(QFile::copy(data.fileName(), live + "/renamed"));
#ifndef Q_OS_WIN
    CHECK(!link(data.fileName().toUtf8(), (live + "/link").toUtf8()));
#endif
    Request request;
    request.dbPath = dir.path() + "/db/library.sqlite";
    Progress progress;
    auto runJob = [&](Action operation) {
        request.action = operation;
        auto r = Catalog::run(request, progress);
        if (!r.error.isEmpty())
            qWarning() << r.error;
        return r;
    };
    request.source.name = "Research";
    request.source.path = live;
    request.source.device = "Shelf A";
    auto r = runJob(Action::Add);
    CHECK(r.error.isEmpty() && r.sources.size() == 1 && r.files == 2 && r.logical == 8);
    CHECK(r.sources[0].online);
    request.page = Page::Overview;
    auto overview = runJob(Action::Read);
    CHECK(overview.error.isEmpty() && overview.rows.size() == 1);
    CHECK(overview.rows[0][2].toInt() == 2 && overview.rows[0][3].toInt() == 8 &&
          overview.rows[0][7].toString() == r.sources[0].id);
    request.source = r.sources[0];
    request.page = Page::Duplicates;
    CHECK(runJob(Action::Read).rows.isEmpty());
    r = runJob(Action::Verify);
    CHECK(r.rows.size() == 2 && r.rows[0][4].toInt() == 1);
    CHECK(r.distinct == 4 && r.extra == 4);
    request.page = Page::Protection;
    request.scope = request.source.id;
    r = runJob(Action::Read);
    CHECK(r.rows.size() == 2 && r.exposed == 4 && r.protectedBytes == 0);
    request.scope.clear();
    auto local = request.dbPath;
    request.archive = dir.path() + "/fixture.disklens";
    CHECK(runJob(Action::Export).error.isEmpty());
    request.dbPath = dir.path() + "/other/library.sqlite";
    auto imported = runJob(Action::Import);
    CHECK(imported.error.isEmpty() && imported.sources.size() == 1 && !imported.sources[0].online &&
          imported.files == 2);
    CHECK(!runJob(Action::Import).error.isEmpty());
    request.dbPath = local;
    request.page = Page::Files;
    request.text = "specimen tiff";
    CHECK(runJob(Action::Read).rows.size() == 1);
    CHECK(QDir().rename(live, live + "-offline"));
    r = runJob(Action::Read);
    CHECK(!r.sources[0].online && r.rows.size() == 1);
    CHECK(r.matches == 1);
    request.archive = dir.path() + "/items.csv";
    request.offset = pageSize;
    request.sort = 1;
    auto csv = runJob(Action::CSV);
    CHECK(csv.error.isEmpty() && csv.matches == 1 && csv.rows.isEmpty());
    QFile report(request.archive);
    CHECK(report.open(QIODevice::ReadOnly));
    auto contents = report.readAll();
    CHECK(contents.contains("Microscopy/specimen.tiff") && contents.contains("Allocated bytes") &&
          !contents.contains("renamed") && contents.count('\n') == 2);
    request.offset = 0;
    request.folder = "Microscopy";
    request.text.clear();
    CHECK(runJob(Action::Read).rows.size() == 1);
    request.folder.clear();
    request.text = "specimen tiff";
    CHECK(!runJob(Action::Index).error.isEmpty());
    CHECK(QDir().rename(live + "-offline", live));
    CHECK(QFile::remove(live + "/renamed"));
    progress.stop = true;
    CHECK(!runJob(Action::Index).error.isEmpty());
    progress.stop = false;
    CHECK(runJob(Action::Read).files == 2);
    CHECK(runJob(Action::Index).files == 1);
    CHECK(runJob(Action::Forget).sources.isEmpty());
    CHECK(data.exists());
    // Load actual one-pass scanner output, including both sides of the nesting case.
    {
        Request job;
        job.page = Page::Files;
        job.dbPath = dir.path() + "/automatic/catalogue.sqlite";
        auto scan = [&](const QString &path) {
            job.stage = std::make_shared<QTemporaryDir>();
            job.source.path = path;
            job.action = Action::Scan;
            QProcess scanner;
            auto env = QProcessEnvironment::systemEnvironment();
            env.insert("DISKLENS_SCAN_STAGE", job.stage->filePath("entries"));
            scanner.setProcessEnvironment(env);
            scanner.start(QCoreApplication::applicationDirPath() + "/disklens-scan",
                          {"--serve", "--live", "--", path});
            scanner.closeWriteChannel();
            if (!scanner.waitForFinished(7000) || scanner.exitCode() != 0) return Result{};
            return Catalog::run(job, progress);
        };
        auto initial = scan(live + "/Microscopy");
        CHECK(initial.error.isEmpty() && !initial.savedSource.isEmpty() && initial.files == 1);
        auto whole = scan(live);
        CHECK(whole.error.isEmpty() && whole.sources.size() == 2 && whole.files == 1);
        job.page = Page::Overview;
        job.action = Action::Read;
        const auto overview = Catalog::run(job, progress);
        CHECK(overview.files == 1 && overview.rows.size() == 2);
        CHECK(overview.rows[0][2].toInt() == 1 && overview.rows[1][2].toInt() == 1);
        job.page = Page::Files;
        job.scope = whole.savedSource;
        job.folder = "Microscopy";
        job.action = Action::Read;
        CHECK(Catalog::run(job, progress).matches == 1);
        job.folder.clear();
        CHECK(QDir().mkpath(live + "/new_%"));
        CHECK(QFile::copy(data.fileName(), live + "/new_%/file"));
        auto nested = scan(live + "/new_%");
        CHECK(nested.error.isEmpty() && nested.savedFolder == "new_%" && nested.savedSource == job.scope);
        CHECK(nested.files == 2 && nested.sources.size() == 2);
        CHECK(QFile::remove(live + "/new_%/file"));
        auto updated = scan(live + "/new_%");
        CHECK(updated.error.isEmpty() && updated.files == 1);
        QFile staged(job.stage->filePath("entries"));
        CHECK(staged.open(QIODevice::WriteOnly | QIODevice::Truncate));
        staged.close();
        CHECK(!Catalog::run(job, progress).error.isEmpty());
        job.action = Action::Read;
        CHECK(Catalog::run(job, progress).files == 1);
    }
    if (!QStandardPaths::findExecutable("rclone").isEmpty()) {
        qputenv("RCLONE_CONFIG", QProcess::nullDevice().toUtf8());
        qputenv("RCLONE_CONFIG_FIXTURE_TYPE", "alias");
        qputenv("RCLONE_CONFIG_FIXTURE_REMOTE", live.toUtf8());
        Source cloud;
        cloud.name = "Fixture";
        cloud.path = cloud.key = "fixture:";
        cloud.volume = "rclone:fixture:";
        cloud.origin = "remote:rclone";
        request.source = cloud;
        r = runJob(Action::Add);
        CHECK(r.error.isEmpty() && r.disk == 0 && r.logical > 0 && r.rows.size() == 1);
    }
    // Exercise the real window and background query with a private settings location.
    QStandardPaths::setTestModeEnabled(true);
    qApp->setApplicationName("DiskLensTest-" + QUuid::createUuid().toString());
    Window window;
    window.show();
    auto *pane = window.findChild<QWidget *>("libraryPane");
    auto *scanner = window.findChild<QPushButton *>("scanner");
    auto *library = window.findChild<QPushButton *>("library");
    auto *tabs = window.findChild<QTabBar *>("libraryReports");
    CHECK(scanner && library && scanner->isChecked());
    library->click();
    CHECK(pane && pane->isVisible() && pane->window() == &window);
    CHECK(tabs && tabs->currentIndex() == int(Page::Overview));
    CHECK(library->isChecked());
    tabs->setCurrentIndex(int(Page::Files));
    scanner->click();
    CHECK(!pane->isVisible() && window.findChild<QPushButton *>("start")->isVisible());
    library->click();
    CHECK(pane->isVisible() && tabs->currentIndex() == int(Page::Files));
    QTimer::singleShot(500, &app, &QApplication::quit);
    return app.exec();
}
