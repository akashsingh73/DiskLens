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
    app.setApplicationName("DiskLensSmoke-" + QUuid::createUuid().toString(QUuid::WithoutBraces));
    QSettings::setDefaultFormat(QSettings::IniFormat);
    QSettings::setPath(QSettings::IniFormat, QSettings::UserScope, dir.path() + "/Settings");
    QSettings::setPath(QSettings::IniFormat, QSettings::SystemScope, dir.path() + "/System");
#ifdef Q_OS_WIN
    // The optional Cloud Files test creates these placeholders on NTFS.
    if (argc >= 3 && app.arguments()[1] == "--check-cloud") {
        QDir sync(app.arguments()[2]);
        DLInfo info{};
        for (const auto &name : {"Remote.bin", "Deferred folder", "Local folder"}) {
            CHECK(dl_inspect(sync.filePath(name).toUtf8().constData(), &info) && info.skipped);
        }
        CHECK(!dl_open(sync.path().toUtf8().constData(), &info));
        QSettings().setValue("readCloud", false);
        Window window;
        window.show();
        window.scan(sync.path());
        auto *table = window.findChild<QTableView *>("results");
        auto *action = window.findChild<QPushButton *>("action");
        CHECK(table && action);
        auto ready = [&] {
            return action->text() == "Rescan" && table->isVisible() && table->model()->rowCount() == 4;
        };
        CHECK(waitFor(ready));
        QPushButton *read = nullptr;
        for (auto *button : window.findChildren<QPushButton *>())
            if (button->isVisible() && button->text().contains("Read Now")) read = button;
        CHECK(read && read->text().startsWith("1 cloud folder"));
        if (argc == 4) CHECK(window.grab().save(app.arguments()[3]));
        read->click();
        CHECK(waitFor([&] { return ready() && !read->isVisible(); }));
        return 0;
    }
#endif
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
        CHECK(shell.findChild<QPushButton *>("chooseQuickScan")->isVisible());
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
            CHECK(f.flush());
            const int days[] = {1, 15, 60, 120, 220, 405, 1040, 2100};
            CHECK(f.setFileTime(QDateTime::currentDateTimeUtc().addDays(-days[i]),
                                QFileDevice::FileModificationTime));
        }
    }
    // Exercise the incremental outline even on hosts where a full scan
    // finishes too quickly to observe an intermediate paint.
    {
        Prefs prefs;
        Outline live(prefs, nullptr);
        auto input = [](int id, int parent, int files, int bytes) {
            return QJsonObject{{"id", id},
                               {"parent", parent},
                               {"directAllocated", bytes},
                               {"directFiles", files},
                               {"directoryBytes", 4096},
                               {"pending", files == 0}};
        };
        CHECK(live.applyBatch({input(0, -1, 0, 0), input(1, 0, 0, 0), input(2, 0, 1, 8000)}));
        CHECK(live.nodes[0].folders == 2 && live.nodes[0].visible.first() == 2);
        CHECK(live.applyBatch({input(1, 0, 2, 16000), input(3, 1, 1, 1000)}));
        CHECK(live.nodes[0].visible.first() == 1 && live.nodes[0].allocated == 41384);
        CHECK(live.nodes[0].files == 4 && live.nodes[0].folders == 3);
        CHECK(live.applyBatch({input(3, 1, 1, 1000)}));
        CHECK(live.nodes[0].allocated == 41384 && live.nodes[0].files == 4);
        CHECK(!live.applyBatch({input(4, 5, 1, 50)}) && live.nodes.size() == 4);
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
    auto *library = window.findChild<QPushButton *>("library");
    auto *scanner = window.findChild<QPushButton *>("scanner");
    auto *reports = window.findChild<QTabBar *>("libraryReports");
    auto *inventory = window.findChild<QTreeWidget *>("libraryRows");
    auto *save = window.findChild<QPushButton *>("saveScan");
    CHECK(library && scanner && scanner->isChecked() && reports && inventory && save);
    library->click();
    CHECK(library->isChecked() && reports->isVisible() && reports->tabText(reports->currentIndex()) == "Overview");
    CHECK(waitFor([&] { return save->isEnabled(); }));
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
    CHECK(waitFor([&] { return save->isEnabled() && save->isVisible(); }));
    if (save->text() != "View Inventory") qWarning() << save->toolTip();
    CHECK(save->text() == "View Inventory" && !QApplication::activeModalWidget());
    save->click();
    CHECK(waitFor([&] { return inventory->isVisible() && inventory->topLevelItemCount() > 0 &&
                               reports->tabText(reports->currentIndex()) == "Inventory"; }));
    CHECK(inventory->window() == &window && library->isChecked());
    CHECK(capture("inventory"));
    reports->setCurrentIndex(0);
    CHECK(waitFor([&] { return inventory->topLevelItemCount() == 1 && inventory->topLevelItem(0)->text(0) == "Workspace"; }));
    CHECK(capture("library"));
    scanner->click();
    CHECK(contains("Projects") && save->text() == "View Inventory");
    save->click();
    CHECK(waitFor([&] { return inventory->isVisible() && inventory->topLevelItemCount() > 1; }));
    auto *scanNow = window.findChild<QPushButton *>("scanSource");
    CHECK(scanNow && scanNow->isVisible() && scanNow->isEnabled());
    scanner->click();
    CHECK(contains("Projects") && contains("Music"));
    table->setColumnWidth(1, 116);
    table->sortByColumn(0, Qt::AscendingOrder);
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
    CHECK(table->horizontalHeader()->sortIndicatorSection() == 0);
    CHECK(table->horizontalHeader()->sortIndicatorOrder() == Qt::AscendingOrder);
    CHECK(table->columnWidth(1) == 116);
    table->sortByColumn(1, Qt::DescendingOrder);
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
    auto *find = window.findChild<QPushButton *>("searchButton");
    auto *hits = window.findChild<QListWidget *>("hits");
    CHECK(find && hits);
    find->click();
    search->setText("sign DE");
    CHECK(waitFor([&] { return hits->isVisible() && hits->count() && hits->item(0)->text() == "Design"; }));
    CHECK(contains("Projects"));
    search->setText("pdf ＲＥＳＵＭＥ");
    CHECK(waitFor([&] { return hits->count() == 1 && hits->item(0)->text() == "Résumé.pdf"; }));
    search->setText("pdf resume");
    CHECK(waitFor([&] {
        return hits->count() == 1 && hits->item(0)->text() == "Résumé.pdf" &&
               window.findChild<QLabel *>("searchStatus")->text().contains("Enter");
    }));
    CHECK(capture("search"));
    QKeyEvent choose(QEvent::KeyPress, Qt::Key_Return, {});
    QApplication::sendEvent(search, &choose);
    CHECK(waitFor(
        [&] { return !search->isVisible() && contains("Résumé.pdf") && table->currentIndex().isValid(); }));
    tabs->setCurrentIndex(TopFiles);
    CHECK(table->model()->rowCount() == 10);
    CHECK(contains("cover.psd"));
    CHECK(capture("topfiles"));
    tabs->setCurrentIndex(FileTypes);
    CHECK(contains(".pdf") && contains(".zip"));
    CHECK(capture("types"));
    tabs->setCurrentIndex(Ages);
    auto *review = window.findChild<QScrollArea *>("review");
    CHECK(review && review->isVisible() && review->widget()->findChildren<QLabel *>("ageBand").size() == 8);
    CHECK(review->widget()->findChildren<QProgressBar *>().size() == 8);
    for (auto *band : review->widget()->findChildren<QProgressBar *>())
        CHECK(band->value() > 0);
    CHECK(capture("ages"));
    tabs->setCurrentIndex(Suggestions);
    CHECK(review->isVisible() && review->widget()->findChild<QPushButton *>("showFolder"));
    CHECK(capture("suggestions"));
    tabs->setCurrentIndex(History);
    CHECK(table->model()->rowCount() == 1);
    tabs->setCurrentIndex(Details);
    up->click();
    for (int i = 0; i < 255; ++i)
        CHECK(root.mkdir(QString("Empty %1").arg(i)));
    // Empty folders occupy no directory blocks on some volumes.
    {
        QFile addition(root.filePath("Empty 254/added.bin"));
        CHECK(addition.open(QIODevice::NewOnly | QIODevice::WriteOnly));
        CHECK(addition.write(QByteArray(8192, 'x')) == 8192);
    }
    action->click();
    CHECK(waitFor([&] {
        return action->text() == "Rescan" && contains("Empty 254") && table->model()->rowCount() == 269;
    }));
    CHECK(table->model()->headerData(2, Qt::Horizontal).toString() == "Change");
    CHECK(table->columnWidth(1) == 116 && table->columnWidth(0) >= 180);
    CHECK(capture("rescan"));
    window.resize(900, 600);
    CHECK(waitFor([&] { return table->horizontalScrollBar()->isVisible(); }));
    CHECK(table->columnWidth(0) >= 180 && table->columnWidth(1) == 116);
    window.resize(1440, 800);
    CHECK(waitFor([&] { return !table->horizontalScrollBar()->isVisible() && table->columnWidth(0) > 250; }));
    window.resize(1280, 788);
    tabs->setCurrentIndex(History);
    CHECK(contains("Empty 254"));
    CHECK(capture("history"));
    tabs->setCurrentIndex(Treemap);
    window.resize(900, 600);
    CHECK(capture("compact"));
    // Drive the Space shortcut through actual selections. The sample PDFs
    // in the map are size fixtures, so generate a real two-page document.
    CHECK(root.mkpath("Previews"));
    {
        QPdfWriter output(root.filePath("Previews/report.pdf"));
        QPainter p(&output);
        p.drawText(100, 400, "First page");
        CHECK(output.newPage());
        p.drawText(100, 400, "Second page");
    }
    {
        QFile file(root.filePath("Previews/info.txt"));
        CHECK(file.open(QIODevice::WriteOnly) && file.write("Preview sample") == 14);
        QImage picture(72, 72, QImage::Format_RGB32);
        picture.fill(Qt::blue);
        CHECK(picture.save(root.filePath("Previews/image.png")));
    }
    tabs->setCurrentIndex(Details);
    window.scan(root.filePath("Previews"));
    CHECK(waitFor(
        [&] { return action->text() == "Rescan" && contains("report.pdf") && contains("info.txt"); }));
    auto preview = [&](QString name, std::function<bool(QDialog *)> check) {
        window.activateWindow();
        table->setFocus();
        table->setCurrentIndex(locate(name));
        if (!waitFor([&] { return table->hasFocus() && table->currentIndex().data().toString() == name; }))
            return false;
        bool shown = false;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &window, [&] {
            if (auto *dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget())) {
                shown = dialog->windowTitle() == name && check(dialog);
                dialog->reject();
            }
        });
        timer.start(20);
        QKeyEvent press(QEvent::KeyPress, Qt::Key_Space, {});
        QApplication::sendEvent(table, &press);
        return shown;
    };
    CHECK(preview("info.txt", [](QDialog *d) {
        auto *text = d->findChild<QPlainTextEdit *>();
        return text && text->isReadOnly() && text->toPlainText() == "Preview sample";
    }));
    CHECK(preview("image.png", [](QDialog *d) {
        for (auto *label : d->findChildren<QLabel *>())
            if (label->pixmap(Qt::ReturnByValue).width() > 48) return true;
        return false;
    }));
#ifdef DISKLENS_PDF
    CHECK(preview("report.pdf", [](QDialog *d) {
        auto *page = d->findChild<QSpinBox *>();
        if (!page || page->maximum() != 2) return false;
        page->setValue(2);
        return page->value() == 2;
    }));
#endif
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
    library->click();
    CHECK(waitFor([&] { return scanNow->isVisible() && scanNow->isEnabled(); }));
    scanNow->click();
    library->click();
    CHECK(waitFor([&] { return action->text() == "Rescan"; }));
    CHECK(library->isChecked() && inventory->isVisible());
    scanner->click();
    CHECK(waitFor([&] { return contains("Projects") && contains("Music"); }));
    CHECK(root.mkpath("Projects/Studio/New artwork"));
    {
        QFile addition(root.filePath("Projects/Studio/New artwork/final.bin"));
        CHECK(addition.open(QIODevice::NewOnly | QIODevice::WriteOnly));
        CHECK(addition.write(QByteArray(16384, 'x')) == 16384);
    }
    tabs->setCurrentIndex(History);
    window.scan(root.filePath("Projects"));
    CHECK(waitFor([&] { return action->text() == "Rescan" && contains("New artwork"); }));
    CHECK(waitFor([&] { return save->isEnabled() && save->text() == "View Inventory"; }));
    save->click();
    CHECK(waitFor([&] { return scanNow->isEnabled() && scanNow->text() == "Scan Folder" &&
                               inventory->topLevelItemCount() > 0; }));
    for (int i = 0; i < inventory->topLevelItemCount(); ++i)
        CHECK(inventory->topLevelItem(i)->text(0).startsWith("Projects/"));
    CHECK(!inventory->findItems("Projects/Studio/New artwork/final.bin", Qt::MatchExactly).isEmpty());
    scanNow->click();
    CHECK(waitFor([&] { return scanner->isChecked() && window.windowTitle().startsWith("Projects") &&
                               action->text() == "Rescan"; }));
    window.scan(root.filePath("missing"));
    CHECK(waitFor([&] { return !action->isEnabled() && !tree->isVisible(); }));
    return 0;
}
