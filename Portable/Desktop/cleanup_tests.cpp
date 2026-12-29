#include "Window.h"

// Keep the entire XDG trash, home and settings inside the test fixture.
#define CHECK(test)                                                                                          \
    do {                                                                                                     \
        if (!(test)) {                                                                                       \
            qCritical() << "Failure" << __LINE__ << #test;                                                   \
            return 1;                                                                                        \
        }                                                                                                    \
    } while (false)

static bool waitFor(const std::function<bool()> &done) {
    QElapsedTimer t;
    t.start();
    do {
        QApplication::processEvents();
        if (done()) return true;
        QThread::msleep(10);
    } while (t.elapsed() < 5000);
    return false;
}

static void press(QWidget *w, int key, Qt::KeyboardModifiers modifiers = {}) {
    QKeyEvent event(QEvent::KeyPress, key, modifiers);
    QApplication::sendEvent(w, &event);
    QKeyEvent release(QEvent::KeyRelease, key, modifiers);
    QApplication::sendEvent(w, &release);
}

int main(int argc, char **argv) {
    QTemporaryDir temp;
    CHECK(temp.isValid());
    QDir root(temp.path());
    CHECK(root.mkpath("data/Trash/files") && root.mkpath("data/Trash/info") && root.mkdir("Sample"));
    qputenv("XDG_DATA_HOME", root.filePath("data").toUtf8());
    qputenv("XDG_CONFIG_HOME", root.filePath("config").toUtf8());
    qputenv("HOME", root.absolutePath().toUtf8());
    QApplication app(argc, argv);
    app.setOrganizationName("DiskLensTests");
    app.setApplicationName("DiskLensCleanup");
    CHECK(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) == root.filePath("data"));
    auto write = [](const QString &path, QByteArray contents) {
        QFile file(path);
        return file.open(QIODevice::NewOnly | QIODevice::WriteOnly) &&
               file.write(contents) == contents.size();
    };
    QString file = root.filePath("Sample/note.txt");
    CHECK(write(file, "original"));
    Window w;
    w.show();
    auto *table = w.findChild<QTableView *>("results");
    auto *action = w.findChild<QPushButton *>("action");
    CHECK(table && action);
    w.scan(root.filePath("Sample"));
    auto ready = [&] {
        return table->isVisible() && table->model()->rowCount() == 1 && action->text() == "Rescan";
    };
    CHECK(waitFor(ready));
    auto confirm = [&](bool permanent, bool accept) {
        w.activateWindow();
        table->setFocus();
        if (!waitFor([&] { return table->hasFocus(); })) return false;
        auto index = table->model()->index(0, 0);
        table->selectionModel()->setCurrentIndex(index, QItemSelectionModel::ClearAndSelect |
                                                            QItemSelectionModel::Rows);
        if (table->selectionModel()->selectedRows().size() != 1) {
            qCritical() << "Missing selection" << index << table->model()->rowCount();
            return false;
        }
        bool handled = false;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &w, [&, accept] {
            auto *dialog = qobject_cast<QDialog *>(app.activeModalWidget());
            if (!dialog) return;
            auto *button = dialog->findChild<QPushButton *>("danger");
            if (!button) {
                qCritical() << dialog->windowTitle();
                dialog->reject();
                return;
            }
            handled = true;
            if (accept)
                button->click();
            else {
                press(dialog, Qt::Key_Return);
                dialog->reject();
            }
        });
        timer.start(0);
        press(table, Qt::Key_Delete, permanent ? Qt::ShiftModifier : Qt::NoModifier);
        if (!handled)
            qCritical() << "Delete shortcut not delivered" << app.activeWindow() << app.focusWidget();
        QApplication::processEvents();
        return handled;
    };
    auto empty = [&] { return action->text() == "Rescan" && !table->isVisible(); };
    CHECK(confirm(true, false));
    CHECK(QFileInfo::exists(file));
    CHECK(confirm(false, true));
    CHECK(waitFor(empty) && !QFileInfo::exists(file));
    QDir trash(root.filePath("data/Trash/files"));
    CHECK(trash.entryList(QDir::Files).size() == 1);
    auto *restore = w.findChild<QPushButton *>("undo");
    CHECK(restore && restore->isVisible());
    const auto second = root.filePath("Sample/later.txt");
    CHECK(write(second, "second move"));
    action->click();
    CHECK(waitFor(ready));
    CHECK(confirm(false, true));
    CHECK(waitFor(empty) && !QFileInfo::exists(second));
    restore->click();
    CHECK(waitFor(ready) && QFileInfo::exists(second) && !QFileInfo::exists(file));
    CHECK(restore->isVisible());
    restore->click();
    CHECK(waitFor([&] { return table->model()->rowCount() == 2 && action->text() == "Rescan"; }));
    CHECK(QFileInfo::exists(file) && QFileInfo::exists(second) && !restore->isVisible());
    CHECK(QFile::remove(second));
    action->click();
    CHECK(waitFor(ready));
    // An external restore consumes the move on rescan and also when the
    // user clicks Undo before rescanning. A different file must block it.
    auto undoWarning = [&] {
        QString warning;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &w, [&] {
            if (auto *box = qobject_cast<QMessageBox *>(app.activeModalWidget())) {
                warning = box->text();
                box->accept();
            }
        });
        timer.start(0);
        restore->click();
        return warning;
    };
    CHECK(confirm(false, true) && waitFor(empty));
    const auto moved = trash.entryList(QDir::Files);
    CHECK(moved.size() == 1 && write(file, "replacement"));
    auto message = undoWarning();
    CHECK(!message.isEmpty() && !message.contains("left it in the trash"));
    CHECK(restore->isVisible() && QFileInfo(file).size() == 11);
    CHECK(QFile::remove(file) && QFile::rename(trash.filePath(moved.first()), file));
    CHECK(undoWarning().isEmpty());
    CHECK(waitFor(ready) && !restore->isVisible() && QFileInfo(file).size() == 8);
    CHECK(confirm(false, true) && waitFor(empty));
    const auto next = trash.entryList(QDir::Files);
    CHECK(next.size() == 1 && QFile::rename(trash.filePath(next.first()), file));
    action->click();
    CHECK(waitFor(ready) && !restore->isVisible());
    CHECK(confirm(true, true));
    CHECK(waitFor(empty) && !QFileInfo::exists(file));
    CHECK(write(file, "second"));
    action->click();
    CHECK(waitFor(ready));
    CHECK(confirm(false, true));
    CHECK(waitFor(empty));
    auto files = trash.entryList(QDir::Files);
    CHECK(files.size() == 1);
    auto reused = trash.filePath(files.first());
    CHECK(QFile::rename(reused, root.filePath("moved")));
    CHECK(write(reused, "unrelated"));
    bool refused = false;
    QTimer::singleShot(0, &w, [&] {
        if (auto *box = qobject_cast<QMessageBox *>(app.activeModalWidget())) {
            refused = true;
            box->accept();
        }
    });
    restore->click();
    CHECK(refused && !QFileInfo::exists(file) && QFileInfo::exists(reused));
    CHECK(root.mkpath("Sample/.cache/child"));
    auto cached = root.filePath("Sample/.cache/keep this.txt");
    CHECK(write(cached, "cached") && write(root.filePath("Sample/.cache/child/item"), "other"));
    action->click();
    CHECK(waitFor(ready));
    auto *tabs = w.findChild<QTabBar *>("views");
    CHECK(tabs);
    tabs->setCurrentIndex(Suggestions);
    auto *move = w.findChild<QPushButton *>("moveSuggestion");
    CHECK(waitFor([&] { return move && move->isVisible(); }));
    QTimer::singleShot(0, &w, [&] {
        if (auto *modal = qobject_cast<QDialog *>(app.activeModalWidget())) {
            if (auto *yes = modal->findChild<QPushButton *>("danger"))
                yes->click();
            else
                modal->reject();
        }
    });
    move->click();
    CHECK(waitFor([&] { return action->text() == "Rescan" && !QFileInfo::exists(cached); }));
    CHECK(tabs->currentIndex() == Suggestions && QFileInfo(root.filePath("Sample/.cache")).isDir());
    CHECK(!QFileInfo::exists(root.filePath("Sample/.cache/child")) && restore->isVisible());
    restore->click();
    CHECK(waitFor([&] { return action->text() == "Rescan" && QFileInfo::exists(cached); }));
    CHECK(QFileInfo::exists(root.filePath("Sample/.cache/child/item")));
    return 0;
}
