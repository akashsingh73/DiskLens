#include "Window.h"
#include "../Native/include/CDiskLens.h"
#include <QtWidgets>
#include <cstdio>

// Drive the actual window and its adjacent scanner executable on a disposable tree.
static bool waitFor(const std::function<bool()> &ready) {
    QElapsedTimer timer;
    timer.start();
    do {
        QApplication::processEvents();
        if (ready()) return true;
        QThread::msleep(10);
    } while (timer.elapsed() < 14000);
    return false;
}

#define CHECK(test)                                                                                          \
    do {                                                                                                     \
        if (!(test)) {                                                                                       \
            std::fprintf(stderr, "Failed at line %d: %s\n", __LINE__, #test);                                \
            return 1;                                                                                        \
        }                                                                                                    \
    } while (false)

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    app.setStyle("Fusion");
    QTemporaryDir dir(QDir::tempPath() + "/DiskLens test XXXXXX");
    CHECK(dir.isValid());
    app.setOrganizationName("DiskLensTests");
    app.setApplicationName("DiskLensSmoke");
    QSettings::setDefaultFormat(QSettings::IniFormat);
    QSettings::setPath(QSettings::IniFormat, QSettings::UserScope, dir.path() + "/Settings");
    QSettings::setPath(QSettings::IniFormat, QSettings::SystemScope, dir.path() + "/System");
    QDir root(dir.path() + "/Workspace");
    CHECK(root.mkpath("."));
    const QString path = root.path();
    qputenv("XDG_DATA_HOME", (dir.path() + "/data").toUtf8());
    const QList<QPair<QString, int>> sample = {{"Projects/Design/cover.psd", 3600},
                                               {"Photos/Raw/frame.dng", 2500},
                                               {"Video/clip.mp4", 1800},
                                               {"Downloads/archive.zip", 1150},
                                               {"Documents/Résumé.pdf", 520},
                                               {"Music/track.flac", 380},
                                               {"Backups/data.bin", 210}};
    for (const auto &[name, kb] : sample) {
        QFile f(root.filePath(name));
        CHECK(root.mkpath(QFileInfo(f).absolutePath()));
        CHECK(f.open(QIODevice::WriteOnly));
        CHECK(f.write(QByteArray(kb * 1000, 'a')) == kb * 1000);
    }
    if (app.arguments().contains("--check-window")) {
        DLInfo info{};
        CHECK(dl_inspect(root.filePath("Documents/Résumé.pdf").toUtf8().constData(), &info));
        CHECK(info.size == 520000 && info.allocated > 0 && !info.directory);
        Window shell;
        shell.show();
        CHECK(waitFor([&] { return shell.isVisible() && !shell.windowIcon().isNull(); }));
        CHECK(shell.findChild<QPushButton *>("start")->isVisible());
        CHECK(shell.findChild<QTabBar *>("views")->count() == 8);
        if (app.arguments().size() == 3) CHECK(shell.grab().save(app.arguments().last()));
        return 0;
    }
    QProcess report;
    auto cli = app.applicationDirPath() + "/disklens-scan";
#ifdef Q_OS_WIN
    cli += ".exe";
#endif
#ifdef Q_OS_WIN
    // Junctions do not require Developer Mode. Alias a real subtree so a
    // mistaken traversal would also inflate the folder or file totals.
    const bool checkJunction = !qEnvironmentVariableIsSet("DISKLENS_TEST_WINE");
    if (checkJunction) {
        QProcess junction;
        junction.setWorkingDirectory(path);
        junction.start(qEnvironmentVariable("SystemRoot") + "/System32/cmd.exe",
                       {"/d", "/c", "mklink", "/J", "alias", "Projects"});
        CHECK(junction.waitForFinished(7000) && junction.exitCode() == 0);
        CHECK(QFileInfo(root.filePath("alias")).isJunction());
    } else {
        std::fprintf(stderr, "Wine test only. Skipping NTFS junction creation.\n");
    }
#endif
    report.start(cli, {"--json", "--top", "2", "--", path});
    CHECK(report.waitForFinished(7000) && report.exitCode() == 0);
    const auto json = QJsonDocument::fromJson(report.readAllStandardOutput()).object();
    CHECK(json["root"].toObject()["files"].toInteger() == sample.size());
    CHECK(json["root"].toObject()["size"].toInteger() == 10160000);
    CHECK(json["topFiles"].toArray().size() == 2);
#ifdef Q_OS_WIN
    if (checkJunction) {
        CHECK(json["skipped"].toInt() == 1);
        CHECK(root.rmdir("alias"));
    }
#endif
    // Real nested files give the map several levels, including a folder with
    // more than twelve branches and files outside a small Top Files list.
    const QList<QPair<QString, int>> folders = {
        {"Projects/Studio", 900},    {"Projects/Client Portal", 490}, {"Projects/Design", 290},
        {"Photos/Travel", 980},      {"Photos/Family", 420},          {"Photos/Raw", 190},
        {"Video/Footage", 860},      {"Video/Exports", 380},          {"Downloads/Installers", 680},
        {"Music/Albums", 640},       {"Documents/Research", 430},     {"Backups/December", 320},
        {"Applications/Tools", 210}, {"Work/Presentations", 160},     {"Libraries/Audio", 130},
        {"Archives/2024", 90},       {"Desktop/Notes", 60},           {"Templates/Brand", 30},
        {"Scratch/.cache", 20}};
    int num = 0;
    for (const auto &[folder, kb] : folders) {
        for (int i = 0; i < 8; ++i) {
            QString name = folder + QString("/Set %1/Item %2.dat").arg(i + 1).arg(++num);
            QFile f(root.filePath(name));
            CHECK(root.mkpath(QFileInfo(f).absolutePath()));
            CHECK(f.open(QIODevice::WriteOnly));
            int size = kb * 1000 / (i + 1);
            CHECK(f.write(QByteArray(size, 'x')) == size);
        }
    }
    QSettings().setValue("limit", 10);
    Window window;
    window.show();
    auto *table = window.findChild<QTableView *>("results");
    auto *tree = window.findChild<QTreeView *>("tree");
    auto *tabs = window.findChild<QTabBar *>("views");
    auto *search = window.findChild<QLineEdit *>("search");
    auto *action = window.findChild<QPushButton *>("action");
    auto *up = window.findChild<QPushButton *>("up");
    auto *back = window.findChild<QPushButton *>("back");
    auto *forward = window.findChild<QPushButton *>("forward");
    auto *map = static_cast<SpaceMap *>(window.findChild<QWidget *>("spaceMap"));
    CHECK(table && tree && tabs && search && up && back && forward && action && map);
    auto locate = [&](const QString &name) {
        for (int i = 0; i < table->model()->rowCount(); ++i) {
            auto index = table->model()->index(i, 0);
            if (index.data().toString() == name) return index;
        }
        return QModelIndex();
    };
    auto contains = [&](const QString &name) { return table->isVisible() && locate(name).isValid(); };
    auto capture = [&](QString suffix) {
        QApplication::processEvents();
        QApplication::processEvents();
        if (argc != 2) return true;
        auto output = app.arguments().at(1);
        if (!suffix.isEmpty()) output.insert(output.size() - 4, "-" + suffix);
        return window.grab().save(output);
    };
    CHECK(capture("welcome"));
    window.scan(path);
    action->click();
    CHECK(!action->isEnabled() && !tree->isVisible());
    window.scan(path);
    // A slow volume can show both branches in a live preview before the
    // finished, navigable tree has been loaded.
    CHECK(waitFor([&] { return action->text() == "Rescan" && contains("Projects") && contains("Music"); }));
    CHECK(!up->isEnabled() && tabs->count() == 8);
    CHECK(tree->model()->rowCount(tree->model()->index(0, 0)) == 14);
    CHECK(waitFor([&] { return !window.findChild<QLabel *>("status")->text().startsWith("Reading"); }));
    CHECK(capture("details"));
    tabs->setCurrentIndex(Treemap);
    CHECK(waitFor([&] { return map->isVisible() && map->tileCount() > 26; }));
    CHECK(capture(""));
    QMouseEvent openTile(QEvent::MouseButtonDblClick, QPointF(15, 12),
                         QPointF(map->mapToGlobal(QPoint(15, 12))), Qt::LeftButton, Qt::LeftButton,
                         Qt::NoModifier);
    QApplication::sendEvent(map, &openTile);
    CHECK(up->isEnabled() && tree->currentIndex().data().toString() == "Projects");
    up->click();
    tabs->setCurrentIndex(Chart);
    CHECK(capture("chart"));
    CHECK(map->tileCount() == 13);
    auto buttonNamed = [&](QString text) -> QPushButton * {
        for (auto *choice : window.findChildren<QPushButton *>("choice"))
            if (choice->text() == text) return choice;
        return nullptr;
    };
    CHECK(buttonNamed("Bar") && buttonNamed("Files") && buttonNamed("On Disk"));
    buttonNamed("Bar")->click();
    CHECK(capture("bars"));
    buttonNamed("Files")->click();
    CHECK(tree->currentIndex().data().toString() == "Workspace");
    buttonNamed("On Disk")->click();
    tabs->setCurrentIndex(Details);
    table->activated(locate("Projects"));
    CHECK(waitFor([&] { return contains("Design") && up->isEnabled(); }));
    table->activated(locate("Design"));
    CHECK(waitFor([&] { return contains("cover.psd"); }));
    back->click();
    CHECK(contains("Studio"));
    forward->click();
    CHECK(waitFor([&] { return contains("cover.psd"); }));
    up->click();
    up->click();
    CHECK(contains("Projects"));
    search->setText("deSIgn");
    CHECK(waitFor([&] { return contains("Design"); }));
    search->setText("Résumé");
    CHECK(waitFor([&] { return contains("Résumé.pdf"); }));
    table->activated(locate("Résumé.pdf"));
    CHECK(waitFor([&] {
        return search->text().isEmpty() && contains("Résumé.pdf") && table->currentIndex().isValid();
    }));
    tabs->setCurrentIndex(TopFiles);
    CHECK(table->model()->rowCount() == 10);
    CHECK(contains("cover.psd"));
    tabs->setCurrentIndex(FileTypes);
    CHECK(contains(".pdf") && contains(".zip"));
    CHECK(capture("types"));
    tabs->setCurrentIndex(Ages);
    CHECK(contains("Last 7 days") && table->model()->rowCount() == 8);
    tabs->setCurrentIndex(Suggestions);
    CHECK(contains(".cache"));
    tabs->setCurrentIndex(History);
    CHECK(table->model()->rowCount() == 1);
    tabs->setCurrentIndex(Details);
    up->click();
    for (int i = 0; i < 255; ++i)
        CHECK(root.mkdir(QString("Empty %1").arg(i)));
    action->click();
    CHECK(waitFor([&] { return contains("Empty 254") && table->model()->rowCount() == 269; }));
    tabs->setCurrentIndex(History);
    CHECK(contains("Empty 254"));
    CHECK(capture("history"));
    tabs->setCurrentIndex(Treemap);
    window.resize(900, 600);
    CHECK(capture("compact"));
    QSettings().setValue("appearance", 2);
    QSettings().setValue("view", int(Treemap));
    Window dark;
    dark.show();
    dark.scan(path);
    auto *darkTree = dark.findChild<QTreeView *>("tree");
    CHECK(waitFor([&] {
        return dark.findChild<QPushButton *>("action")->text() == "Rescan" && darkTree->isVisible() &&
               darkTree->model()->rowCount() > 0;
    }));
    if (argc == 2) {
        auto image = app.arguments().at(1);
        image.insert(image.size() - 4, "-dark");
        QApplication::processEvents();
        CHECK(dark.grab().save(image));
    }
    window.scan(root.filePath("missing"));
    CHECK(waitFor([&] { return !action->isEnabled() && !tree->isVisible(); }));
    return 0;
}
