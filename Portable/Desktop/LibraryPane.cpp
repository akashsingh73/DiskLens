#include "LibraryPane.h"

using namespace Catalog;

Source LibraryPane::selected() const {
    for (auto &s : result.sources)
        if (s.id == sources->currentData())
            return s;
    return {};
}
QString LibraryPane::date(qint64 value) const {
    return value ? QLocale().toString(QDateTime::fromMSecsSinceEpoch(value), QLocale::ShortFormat)
                 : "Not indexed";
}
std::shared_ptr<QTemporaryDir> LibraryPane::beginScan() const {
    const auto home = QFileInfo(request.dbPath).absolutePath();
    QDir().mkpath(home);
    return std::make_shared<QTemporaryDir>(home + "/scan-XXXXXX");
}
void LibraryPane::saveInventory(std::shared_ptr<QTemporaryDir> stage, const QString &path,
                                qint64 started, int gaps) {
    Request next;
    next.stage = std::move(stage);
    next.source.path = path;
    next.started = started;
    next.gaps = gaps;
    pending.enqueue(next);
    saveError.clear();
    if (!job) refresh(Action::Scan);
}
void LibraryPane::refresh(Action action, Source source) {
    if (closing && action != Action::Scan) return;
    if (job) {
        if (action == Action::Read)
            debounce.start();
        return;
    }
    debounce.stop();
    request.scope = sources->currentData().toString();
    request.text = search->text();
    request.page = Page(tabs->currentIndex());
    setReport(request.page);
    request.action = action;
    if (action == Action::Scan) {
        auto next = pending.dequeue();
        source = next.source;
        request.stage = std::move(next.stage);
        request.gaps = next.gaps;
        request.started = next.started;
    }
    request.sort = sortBy->currentIndex();
    csv->setEnabled(false);
    request.source = source;
    auto flag = job = std::make_shared<Progress>();
    stop->setVisible(action == Action::Index || action == Action::Verify || action == Action::Add ||
                     action == Action::Login || action == Action::CSV || action == Action::Import ||
                     action == Action::Export);
    for (auto button : {add, cloud, index, edit, verify, forget, next, prev, scanNow})
        button->setEnabled(false);
    status->setText(action == Action::Read ? "Reading saved index…" :
                    action == Action::Scan ? "Saving scan to Library…" : "Working…");
    if (stateChanged) stateChanged();
    auto resultBox = std::make_shared<Result>();
    worker = QThread::create([resultBox, flag, task = request] {
        *resultBox = Catalog::run(task, *flag);
    });
    connect(worker, &QThread::finished, this, [this, resultBox, task = request] {
        worker->deleteLater();
        worker = nullptr;
        job.reset();
        request.stage.reset();
        stop->hide();
        if (task.action != Action::Read && task.action != Action::Export && task.action != Action::CSV &&
            catalogueChanged) catalogueChanged();
        if (closing) {
            if (pending.isEmpty()) window()->close();
            else refresh(Action::Scan);
            return;
        }
        if (task.action == Action::Scan) {
            savedPath = task.source.path;
            savedSource = resultBox->savedSource;
            savedFolder = resultBox->savedFolder;
            saveError = resultBox->error;
        }
        if (resultBox->error.isEmpty()) {
            result = std::move(*resultBox);
            showResult(task);
        } else {
            status->setText(resultBox->error);
            if (task.action != Action::Read && task.action != Action::Scan) {
                QMessageBox::information(this, "DiskLens Library", resultBox->error);
                refresh();
            }
        }
        if (!job && !pending.isEmpty()) refresh(Action::Scan);
        if (!job) controls();
        if (stateChanged) stateChanged();
    }, Qt::QueuedConnection);
    worker->start();
}

LibraryPane::~LibraryPane() {
    if (worker) {
        cancel();
        worker->wait();
        delete worker;
    }
}

bool LibraryPane::prepareClose() {
    if (!job) return true;
    closing = true;
    debounce.stop();
    if (request.action != Action::Scan) cancel();
    return false;
}

void LibraryPane::cancel() {
    if (job) job->stop = true;
}

void LibraryPane::reload() { refresh(); }

void LibraryPane::find() {
    if (!search->isEnabled()) tabs->setCurrentIndex(int(Page::Files));
    search->setFocus();
    search->selectAll();
}

void LibraryPane::setScanning(bool active) {
    scanning = active;
    scanNow->setEnabled(!active && !job);
    add->setEnabled(!active);
}

Source LibraryPane::covering(const QString &path) const {
    Source found;
#ifdef Q_OS_WIN
    constexpr auto sensitivity = Qt::CaseInsensitive;
#else
    constexpr auto sensitivity = Qt::CaseSensitive;
#endif
    for (const auto &source : result.sources) {
        if (!source.online || !source.origin.isEmpty()) continue;
        QString prefix = source.path.endsWith('/') ? source.path : source.path + "/";
        if (!QString::compare(path, source.path, sensitivity)) return source;
        if (path.startsWith(prefix, sensitivity) && source.path.size() > found.path.size()) found = source;
    }
    return found;
}

bool LibraryPane::contains(const QString &path) const {
    if (savedPath == path && !savedSource.isEmpty() && sources->findData(savedSource) >= 0) return true;
    return !covering(path).id.isEmpty();
}

void LibraryPane::openScan(const QString &path) {
    if (job || path.isEmpty()) return;
    if (savedPath == path && !savedSource.isEmpty() && sources->findData(savedSource) >= 0) {
        inventory(savedSource, savedFolder);
        return;
    }
    auto known = covering(path);
    if (!known.id.isEmpty()) {
        auto relative = path.mid(known.path.size());
        if (relative.startsWith('/')) relative.remove(0, 1);
        inventory(known.id, relative);
    }
}

void LibraryPane::inventory(const QString &source, const QString &folder) {
    QSignalBlocker blockSources(sources), blockTabs(tabs);
    sources->setCurrentIndex(qMax(0, sources->findData(source)));
    tabs->setCurrentIndex(int(Page::Files));
    search->clear();
    request.folder = folder;
    request.offset = 0;
    table->clear();
    refresh();
}

void LibraryPane::addLocation(const QString &path) {
    if (path.isEmpty()) return;
    Source source;
    source.path = path;
    source.name = QFileInfo(path).fileName();
    if (source.name.isEmpty()) source.name = path;
    configure(source, true);
}

void LibraryPane::setReport(Page page) {
    bool home = page == Page::Overview;
    overview->setVisible(home);
    scope->setVisible(!home);
    location->setVisible(!home);
    search->setPlaceholderText(page == Page::Footprint ? "Filter projects, top-level folders and sources"
                               : request.folder.isEmpty() ? "Search saved names, paths and sources"
                                                          : "Search within this folder");
    search->setEnabled(page != Page::History);
    empty->setVisible(home && result.sources.isEmpty());
    table->setVisible(!home || !result.sources.isEmpty());
    up->setVisible(!request.folder.isEmpty());
    up->setToolTip(request.folder);
    sortBy->setVisible(page == Page::Files);
    csv->setVisible(page == Page::Files);
}


void LibraryPane::controls() {
    auto s = selected();
    add->setEnabled(!scanning);
    cloud->setEnabled(true);
    edit->setEnabled(!s.id.isEmpty());
    forget->setEnabled(!s.id.isEmpty());
    verify->setEnabled(s.online && s.scanned);
    index->setEnabled(s.online || s.remote());
    index->setText(s.remote() ? "Refresh cloud" : "Update Index");
    scanNow->setVisible(s.online);
    scanNow->setText(request.folder.isEmpty() ? "Scan Now" : "Scan Folder");
    scanNow->setEnabled(!scanning);
    prev->setVisible(request.offset > 0 || result.more);
    next->setVisible(request.offset > 0 || result.more);
    next->setEnabled(result.more);
    csv->setEnabled(result.matches > 0);
    forget->setText(s.managed() ? "Sign out and remove index…" : "Remove from Library…");
    prev->setEnabled(request.offset > 0);
}
void LibraryPane::showResult(const Request &task) {
    setReport(task.page);
    const auto current = result.focus.isEmpty() ? sources->currentData().toString() : result.focus;
    {
        QSignalBlocker block(sources);
        sources->clear();
        sources->addItem("All sources", "");
        for (const auto &s : result.sources)
            sources->addItem(s.name + "  ·  " +
                                 (s.remote() ? "Cloud"
                                  : s.online ? "Connected"
                                             : "Offline"),
                             s.id);
        sources->setCurrentIndex(qMax(0, sources->findData(current)));
    }
    const auto s = selected();
    location->setText(s.id.isEmpty() ? QString("%1 saved sources   ·   Select a source to rescan or verify it")
                                           .arg(result.sources.size())
                                     : s.place + "   " + native(s.path) + "   ·   " + date(s.scanned) +
                                           (s.gaps ? "   ·   Partial coverage" : ""));
    stats->setText(prefs.bytes(result.disk, true) + " on disk     " + prefs.bytes(result.logical, true) +
                   " logical     " + countNoun(result.files, "file"));
    table->clear();
    QStringList headers;
    QString note;
    switch (task.page) {
    case Page::Overview:
        headers = {"Saved source", "Status", "Files", "Logical size", "On disk", "Last indexed", "Location"};
        note = "Double-click a source to open its saved inventory. Totals include copies.";
        if (result.sources.isEmpty()) stats->setText("Storage overview");
        else stats->setText(countNoun(result.sources.size(), "source") + "     " + stats->text());
        break;
    case Page::Footprint:
        headers = {"Project", "Source", "Top-level folder", "Files", "On disk", "Logical size", "Location"};
        note = "Double-click a folder to browse it. Cloud listings use zero local space.";
        break;
    case Page::History:
        headers = {"Source", "Indexed", "Files", "On disk", "Coverage"};
        break;
    case Page::Files:
        headers = {"Relative path", "Source", "Logical size", "On disk", "Kind", "Status"};
        note = "Double-click a folder to browse or a file for exact details.";
        if (!task.folder.isEmpty())
            note = task.folder + "   ·   " + note;
        break;
    case Page::Duplicates:
        stats->setText(prefs.bytes(result.distinct, true) + " distinct verified     " +
                       prefs.bytes(result.extra, true) + " additional copies     " +
                       countNoun(result.multiple, "matching group"));
        headers = {"Relative path", "Source", "Logical size", "Copies", "Labelled disks", "Checked"};
        note = "Verified SHA-256 matches. Extra copies can be intentional backups.";
        break;
    case Page::Protection:
        stats->setText(prefs.bytes(result.exposed, true) + " on one labelled disk     " +
                       prefs.bytes(result.protectedBytes, true) + " on multiple disks     " +
                       countNoun(result.uncertain, "unverified or unlabelled file"));
        headers = {"Relative path", "Source", "Logical size", "Copies", "Labelled disks", "Checked"};
        note = "No confirmed second disk. Includes all locations sharing the selected volume or physical ID.";
        break;
    }
    table->setColumnCount(headers.size());
    table->setHeaderLabels(headers);
    for (const auto &row : result.rows) {
        QStringList values;
        for (int i = 0; i < headers.size(); ++i)
            values << row[i].toString();
        auto format = [&](int i) { values[i] = prefs.bytes(row[i].toLongLong(), true); };
        switch (task.page) {
        case Page::Overview: {
            if (row[8].toBool())
                note = "Drive sizes include saved folders. Overview totals count each file once.";
            for (const auto &root : result.sources) {
                if (root.id != row[7].toString()) continue;
                values[1] = root.remote() ? "Cloud" : root.online ? "Connected"
                            : root.origin.isEmpty() ? "Offline" : "Snapshot";
                if (root.gaps) values[1] += " · Partial";
                if (values[6].isEmpty()) values[6] = native(root.path);
                break;
            }
            values[2] = countText(row[2].toLongLong());
            format(3);
            format(4);
            values[5] = date(row[5].toLongLong());
            break;
        }
        case Page::Footprint:
            if (values[2].isEmpty())
                values[2] = "Files at root";
            format(4);
            format(5);
            break;
        case Page::History:
            values[1] = date(row[1].toLongLong());
            format(3);
            values[4] = row[4].toLongLong() ? "Partial" : "Complete";
            break;
        default:
            format(2);
            if (task.page == Page::Files) {
                format(3);
                values[4] =
                    QStringList{"File", "Folder", "Cloud file", "Cloud folder", "Link"}.value(row[4].toInt());
                values[5] = row[5].toBool() ? "Indexed" : "Previously seen";
            } else {
                values[5] = row[5].isNull() ? "Unverified" : date(row[5].toLongLong() * 1000);
            }
        }
        auto *item = new QTreeWidgetItem(table, values);
        if (task.page == Page::Files) {
            auto modified = row[7].toLongLong();
            auto detail =
                QString("%1\n\n%2 bytes logical\n%3 bytes on disk\nModified  %4\nItem ID  %5\nSHA-256  %6")
                    .arg(values[1], row[2].toString(), row[3].toString(),
                         modified > 0 ? QDateTime::fromSecsSinceEpoch(modified).toString(Qt::ISODate)
                                      : "Unknown",
                         row[8].toString(), row[9].isNull() ? "Unverified" : row[9].toString());
            item->setData(0, Qt::UserRole + 3, detail);
            item->setToolTip(2, row[2].toString() + " bytes");
            item->setToolTip(3, row[3].toString() + " bytes");
        }
        item->setToolTip(0, values[0]);
        if (task.page == Page::Footprint && !row[2].toString().isEmpty()) {
            item->setData(0, Qt::UserRole + 1, row[2]);
            item->setData(0, Qt::UserRole + 2, row[7]);
        }
        if (task.page == Page::Files && (row[4].toInt() == 1 || row[4].toInt() == 3)) {
            item->setData(0, Qt::UserRole + 1, row[0]);
            item->setData(0, Qt::UserRole + 2, row[6]);
        }
        if (task.page == Page::Overview) {
            item->setData(0, Qt::UserRole + 2, row[7]);
            item->setIcon(0, glyph(DiskIcon, prefs.accent()));
            item->setToolTip(6, values[6]);
        } else if (task.page != Page::Footprint && task.page != Page::History) {
            for (const auto &root : result.sources)
                if (root.id == row[6].toString())
                    item->setData(0, Qt::UserRole,
                                  root.path + (root.path.endsWith(':') || root.path.endsWith('/') ? "" : "/") +
                                      row[0].toString());
        }
    }
    for (int i = 1; i < headers.size(); ++i) {
        table->resizeColumnToContents(i);
        table->setColumnWidth(i, qBound(88, table->columnWidth(i) + 8, 184));
    }
    if (result.sources.isEmpty())
        note = "Scan a drive or connect a cloud account to begin. Your inventory stays on this computer.";
    if (result.skipped)
        note = QString("%1 changed or unavailable files skipped. Rescan to refresh.").arg(result.skipped);
    if (task.offset || result.more)
        note = QString("Rows %1–%2    ").arg(task.offset + 1).arg(task.offset + result.rows.size()) + note;
    if (task.page == Page::Files)
        note = QString("%1 matching items    ").arg(result.matches) + note;
    if (task.action == Action::CSV)
        note = QString("Saved %1 rows to CSV").arg(result.matches);
    status->setText(note);
}

void LibraryPane::configure(Source s, bool adding) {
    QDialog dialog(this);
    dialog.setWindowTitle(adding ? "Add to Library" : "Edit source");
    auto *form = new QFormLayout(&dialog);
    QLineEdit name(s.name), place(s.place), project(s.project), device(s.device);
    form->addRow("Source", &name);
    form->addRow("Physical location", &place);
    form->addRow("Project", &project);
    project.setPlaceholderText("Use top-level folders");
    if (!s.remote()) {
        form->addRow("Physical disk ID", &device);
        form->addRow(
            "Use one ID for all volumes on the same disk.\nProtection counts distinct labelled disks only.",
            new QWidget);
    }
    QDialogButtonBox buttons(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    buttons.button(QDialogButtonBox::Ok)->setText(adding ? "Add and index" : "Save");
    form->addRow(&buttons);
    connect(&buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    connect(&buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    if (dialog.exec() != QDialog::Accepted || name.text().trimmed().isEmpty())
        return;
    s.name = name.text().trimmed();
    s.place = place.text();
    s.project = project.text();
    s.device = device.text();
    request.offset = 0;
    if (adding) {
        QSignalBlocker block(tabs);
        tabs->setCurrentIndex(int(Page::Files));
        search->clear();
        request.folder.clear();
    }
    refresh(adding ? Action::Add : Action::Edit, s);
}

void LibraryPane::addCloud() {
    QDialog dialog(this);
    dialog.setWindowTitle("Add a cloud account");
    auto *form = new QVBoxLayout(&dialog);
    auto label = [&](const QString &text) {
        auto *line = new QLabel(text);
        line->setWordWrap(true);
        line->setMinimumWidth(410);
        form->addWidget(line);
    };
    label("Sign in through your browser. DiskLens will add the drive and open Inventory. Repeat to add "
          "another account.");
    auto choice = [&](const QString &name, int value) {
        auto *button = new QPushButton(name);
        form->addWidget(button);
        connect(button, &QPushButton::clicked, &dialog, [&dialog, value] { dialog.done(value); });
    };
    choice("Sign in with OneDrive (no extra setup)", 2);
    choice("Sign in with Google Drive (custom client recommended)", 1);
    label("rclone is retiring its shared Google client ID. If Google blocks sign-in, import your own Google "
          "Desktop app OAuth JSON once.");
    choice("Use Google desktop client…", 3);
    label("The built-in rclone connector requests Google metadata access or Microsoft read access, with "
          "offline refresh. DiskLens lists metadata without downloading file contents.");
    choice("Choose a synced folder…", 4);
    choice("Use an existing rclone connection…", 5);
    choice("Cancel", 0);
    const int action = dialog.exec();
    if (action == 0)
        return;
    if (action == 4) {
        add->click();
        return;
    }
    if (action == 5) {
        existingRemote();
        return;
    }
    request.archive.clear();
    if (action == 3) {
        request.archive =
            QFileDialog::getOpenFileName(this, "Google Desktop OAuth client", {}, "Desktop client (*.json)");
        if (request.archive.isEmpty())
            return;
    }
    Source login;
    login.origin = action == 2 ? "onedrive" : "drive";
    search->clear();
    request.offset = 0;
    request.folder.clear();
    {
        QSignalBlocker block(tabs);
        tabs->setCurrentIndex(int(Page::Files));
    }
    search->setEnabled(true);
    search->setPlaceholderText("Search saved names, paths and sources");
    refresh(Action::Login, login);
}
void LibraryPane::existingRemote() {
    auto exe = QStandardPaths::findExecutable("rclone");
    QProcess list;
    list.setStandardInputFile(QProcess::nullDevice());
    QMap<QString, QString> accounts;
    if (!exe.isEmpty()) {
        list.start(exe, {"listremotes", "--json", "--ask-password=false"});
        if (list.waitForFinished(4000) && list.exitCode() == 0) {
            const auto remotes = QJsonDocument::fromJson(list.readAllStandardOutput()).array();
            for (const auto &r : remotes) {
                auto remote = r.toObject();
                accounts.insert(remote["name"].toString(), remote["type"].toString());
            }
        } else if (list.state() == QProcess::NotRunning) {
            // Older releases list account names without provider information.
            list.readAllStandardOutput();
            list.start(exe, {"listremotes", "--ask-password=false"});
            if (list.waitForFinished(4000) && list.exitCode() == 0) {
                const auto names = QString::fromUtf8(list.readAllStandardOutput())
                                       .remove('\r')
                                       .split('\n', Qt::SkipEmptyParts);
                for (const auto &name : names)
                    if (name.endsWith(':'))
                        accounts.insert(name.chopped(1), "rclone");
            }
        }
    }
    if (accounts.isEmpty()) {
        QMessageBox::information(
            this, "Add Cloud",
            "Use Scan Drive or Folder for synced folders. For an existing rclone remote, add a Google "
            "Drive or OneDrive account with rclone config and reopen DiskLens.");
        return;
    }
    const auto choice =
        QInputDialog::getItem(this, "Add Cloud", "List cloud metadata from this configured rclone account",
                              accounts.keys(), 0, false);
    if (!accounts.contains(choice) || choice.isEmpty() || choice.startsWith('-') || choice.contains(',') ||
        choice.contains(':'))
        return;
    bool accepted = false;
    auto folder = QInputDialog::getText(this, "Add Cloud",
                                        "Folder within the account (leave blank for the entire account)",
                                        QLineEdit::Normal, {}, &accepted);
    if (!accepted)
        return;
    auto parts = folder.split('/', Qt::SkipEmptyParts);
    if (parts.contains("..") || parts.contains(".")) {
        QMessageBox::information(this, "Add Cloud", "Choose a relative folder within the account.");
        return;
    }
    const auto type = accounts.value(choice);
    const auto provider = type == "drive"      ? QString("Google Drive")
                          : type == "onedrive" ? QString("OneDrive")
                                               : type;
    Source s;
    s.base = parts.join('/');
    s.path = s.key = choice + ":" + s.base;
    s.volume = "rclone:" + type + ":" + choice;
    s.origin = "remote:" + provider;
    s.name = provider + " · " + (parts.isEmpty() ? choice : parts.last());
    configure(s, true);
}

LibraryPane::LibraryPane(const Prefs &pref, QWidget *quickScan) : prefs(pref) {
    setObjectName("libraryPane");
    tabs->setObjectName("libraryReports");
    tabs->setDrawBase(false);
    table->setObjectName("libraryRows");
    sources->setObjectName("librarySources");
    search->setObjectName("librarySearch");
    scanNow->setObjectName("scanSource");
    request.dbPath =
        QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation) + "/Library/catalogue.sqlite";
    auto *body = new QVBoxLayout(this);
    body->setContentsMargins(18, 16, 18, 12);
    body->setSpacing(12);
    for (auto l : {stats, location, status}) {
        l->setTextFormat(Qt::PlainText);
        l->setWordWrap(true);
    }
    stats->setObjectName("libraryStats");
    auto *toolsLayout = new QHBoxLayout(tools);
    toolsLayout->setContentsMargins(4, 0, 0, 0);
    search->addAction(glyph(SearchIcon, prefs.muted()), QLineEdit::LeadingPosition);
    search->setClearButtonEnabled(true);
    search->setMaximumWidth(480);
    toolsLayout->addWidget(search, 1);
    toolsLayout->addStretch();
    toolsLayout->addWidget(cloud);
    add->setObjectName("primary");
    toolsLayout->addWidget(add);

    auto *nav = new QHBoxLayout;
    tabs->setExpanding(false);
    for (auto name : {"Overview", "Inventory", "Footprint", "Duplicates", "Protection", "History"})
        tabs->addTab(name);
    nav->addWidget(tabs);
    nav->addStretch();
    auto *reload = new QPushButton("Refresh");
    nav->addWidget(reload);
    auto *exchange = new QPushButton("More ▾");
    nav->addWidget(exchange);
    body->addLayout(nav);
    body->addWidget(stats);
    auto *quick = new QVBoxLayout(overview);
    quick->setContentsMargins(0, 0, 0, 0);
    auto *title = new QLabel("Quick scan");
    title->setObjectName("heading");
    quick->addWidget(title);
    quick->addWidget(quickScan);
    body->addWidget(overview);
    auto *actions = new QHBoxLayout(scope);
    actions->setContentsMargins(0, 0, 0, 0);
    sources->setMinimumWidth(150);
    sources->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    actions->addWidget(sources, 1);
    for (auto b : {scanNow, index, verify, edit, forget})
        actions->addWidget(b);
    connect(scanNow, &QPushButton::clicked, this, [this] {
        const auto s = selected();
        if (s.online && !scanning && scan)
            scan(request.folder.isEmpty() ? s.path : QDir(s.path).filePath(request.folder));
    });
    auto *menu = new QMenu(exchange);
    exchange->setMenu(menu);
    auto *setup = menu->addAction("Set up a labelled source…", this, [this] {
        if (!job) addLocation(QFileDialog::getExistingDirectory(this, "Choose a drive or folder"));
    });
    menu->addSeparator();
    auto *save = menu->addAction("Export selected inventory…", this, [this] {
        if (job)
            return;
        auto s = selected();
        auto file = QFileDialog::getSaveFileName(this, "Export private inventory", s.name + ".disklens",
                                                 "DiskLens (*.disklens)");
        if (!file.isEmpty()) {
            request.archive = file;
            refresh(Action::Export, s);
        }
    });
    connect(menu, &QMenu::aboutToShow, this,
            [this, save, setup] {
                save->setEnabled(!job && selected().scanned > 0);
                setup->setEnabled(!job);
            });
    menu->addAction("Import offline inventory…", this, [this] {
        if (job)
            return;
        auto file =
            QFileDialog::getOpenFileName(this, "Import a trusted inventory", {}, "DiskLens (*.disklens)");
        if (!file.isEmpty()) {
            request.archive = file;
            refresh(Action::Import);
        }
    });
    body->addWidget(scope);
    body->addWidget(location);
    auto *intro = new QVBoxLayout(empty);
    intro->setContentsMargins(0, 16, 0, 0);
    intro->setSpacing(12);
    const auto disk = QStorageInfo::root();
    if (disk.isReady() && disk.bytesTotal() > 0) {
        auto *capacity = new QLabel("Startup disk     " + prefs.bytes(disk.bytesAvailable(), true) +
                                    " available of " + prefs.bytes(disk.bytesTotal(), true));
        capacity->setObjectName("heading");
        auto *used = new QProgressBar;
        used->setRange(0, 10000);
        used->setValue(qBound(0, int(10000.0 * (1.0 - double(disk.bytesAvailable()) / disk.bytesTotal())), 10000));
        used->setTextVisible(false);
        used->setFixedHeight(9);
        used->setAccessibleName("Used space on the startup disk");
        intro->addWidget(capacity);
        intro->addWidget(used);
        intro->addSpacing(16);
    }
    auto *heading = new QLabel("Search your drives offline");
    heading->setObjectName("libraryStats");
    intro->addWidget(heading);
    auto *help = new QLabel("Every scan saves file names, paths, dates and sizes locally. Rescan to update them.");
    help->setWordWrap(true);
    help->setObjectName("muted");
    intro->addWidget(help);
    auto *connectors = new QHBoxLayout;
    auto *local = new QPushButton("Scan a drive or folder");
    auto *online = new QPushButton("Connect Google Drive or OneDrive");
    for (auto b : {local, online}) {
        b->setMinimumHeight(54);
        b->setProperty("target", true);
        connectors->addWidget(b);
    }
    connect(local, &QPushButton::clicked, add, &QPushButton::click);
    connect(online, &QPushButton::clicked, cloud, &QPushButton::click);
    intro->addLayout(connectors);
    intro->addStretch();
    body->addWidget(empty, 1);
    auto *find = new QHBoxLayout;
    find->addWidget(up);
    find->addStretch();
    sortBy->addItems({"On disk", "Logical size", "Path", "Modified"});
    sortBy->setAccessibleName("Sort inventory");
    find->addWidget(sortBy);
    find->addWidget(csv);
    connect(sortBy, &QComboBox::currentIndexChanged, this, [this] {
        request.offset = 0;
        refresh();
    });
    connect(csv, &QPushButton::clicked, this, [this] {
        if (job)
            return;
        auto file = QFileDialog::getSaveFileName(this, "Export all matching rows", "DiskLens inventory.csv",
                                                 "CSV (*.csv)");
        if (file.isEmpty())
            return;
        request.archive = file;
        refresh(Action::CSV);
    });
    body->addLayout(find);
    table->setRootIsDecorated(false);
    table->setAlternatingRowColors(true);
    table->setUniformRowHeights(true);
    table->setTextElideMode(Qt::ElideMiddle);
    table->setColumnCount(7);
    table->header()->setStretchLastSection(false);
    table->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    body->addWidget(table, 1);
    auto *bottom = new QHBoxLayout;
    bottom->addWidget(status, 1);
    bottom->addWidget(stop);
    bottom->addWidget(prev);
    bottom->addWidget(next);
    body->addLayout(bottom);
    debounce.setSingleShot(true);
    debounce.setInterval(200);
    connect(&debounce, &QTimer::timeout, this, [this] { refresh(); });
    connect(&ticker, &QTimer::timeout, this, [this] {
        if (job && request.action == Action::Login && !job->files)
            status->setText("Finish signing in through your browser. Your drive will appear here.");
        else if (job && stop->isVisible())
            status->setText(countNoun(job->files, "file") + " processed…");
    });
    ticker.start(300);
    connect(add, &QPushButton::clicked, this, [this] {
        auto path = QFileDialog::getExistingDirectory(this, "Scan a drive or folder and update Library");
        if (!path.isEmpty() && scan && !scanning) scan(path);
    });
    connect(cloud, &QPushButton::clicked, this, [this] { addCloud(); });
    connect(edit, &QPushButton::clicked, this, [this] { configure(selected(), false); });
    connect(index, &QPushButton::clicked, this, [this] { refresh(Action::Index, selected()); });
    connect(verify, &QPushButton::clicked, this, [this] {
        QDialog dialog(this);
        dialog.setWindowTitle("Verify file contents");
        auto *layout = new QVBoxLayout(&dialog);
        auto *intro = new QLabel("Read local files on this source and compare full SHA-256 checksums. "
                                 "This can take hours on large drives. Cloud-only entries and links are skipped.");
        intro->setWordWrap(true);
        layout->addWidget(intro);
        auto *candidates = new QRadioButton("Possible duplicates with matching sizes");
        auto *unchecked = new QRadioButton("All unchecked files");
        auto *recheck = new QRadioButton("Recheck every file");
        candidates->setChecked(request.verifyMode == 0);
        unchecked->setChecked(request.verifyMode == 1);
        recheck->setChecked(request.verifyMode == 2);
        layout->addWidget(candidates);
        layout->addWidget(unchecked);
        layout->addWidget(recheck);
        auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
        buttons->button(QDialogButtonBox::Ok)->setText("Verify");
        layout->addWidget(buttons);
        connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
        connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
        if (dialog.exec() != QDialog::Accepted)
            return;
        request.verifyMode = candidates->isChecked() ? 0 : unchecked->isChecked() ? 1 : 2;
        refresh(Action::Verify, selected());
    });
    connect(forget, &QPushButton::clicked, this, [this] {
        if (QMessageBox::question(
                this, selected().managed() ? "Sign out and remove index" : "Remove from Library",
                selected().managed()
                    ? "Sign out on this computer and remove the saved index? Cloud files stay untouched. "
                      "Manage the provider grant separately."
                    : "Remove the saved index and history for this source? Original files stay untouched.",
                QMessageBox::Yes | QMessageBox::No, QMessageBox::No) == QMessageBox::Yes)
            refresh(Action::Forget, selected());
    });
    connect(reload, &QPushButton::clicked, this, [this] { refresh(); });
    connect(tabs, &QTabBar::currentChanged, this, [this](int i) {
        table->clear();
        request.folder.clear();
        if (i == int(Page::Overview)) {
            QSignalBlocker block(sources);
            sources->setCurrentIndex(0);
            search->clear();
        }
        request.offset = 0;
        refresh();
    });
    connect(sources, &QComboBox::currentIndexChanged, this, [this] {
        request.folder.clear();
        request.offset = 0;
        refresh();
    });
    connect(up, &QPushButton::clicked, this, [this] {
        auto slash = request.folder.lastIndexOf('/');
        request.folder.truncate(qMax<qsizetype>(0, slash));
        request.offset = 0;
        refresh();
    });
    connect(search, &QLineEdit::textEdited, this, [this] {
        if (tabs->currentIndex() == int(Page::Overview)) {
            QSignalBlocker block(tabs);
            tabs->setCurrentIndex(int(Page::Files));
            setReport(Page::Files);
        }
        request.offset = 0;
        debounce.start();
    });
    connect(stop, &QPushButton::clicked, this, [this] {
        if (job)
            job->stop = true;
    });
    connect(prev, &QPushButton::clicked, this, [this] {
        request.offset = qMax(0, request.offset - pageSize);
        refresh();
    });
    connect(next, &QPushButton::clicked, this, [this] {
        request.offset += pageSize;
        refresh();
    });
    connect(table, &QTreeWidget::itemDoubleClicked, this, [this](QTreeWidgetItem *item) {
        if (job)
            return;
        auto folder = item->data(0, Qt::UserRole + 1).toString();
        if (request.page == Page::Overview || !folder.isEmpty()) {
            inventory(item->data(0, Qt::UserRole + 2).toString(), folder);
            return;
        }
        auto path = item->data(0, Qt::UserRole).toString();
        if (!path.isEmpty()) {
            auto details = item->data(0, Qt::UserRole + 3).toString();
            if (!details.isEmpty()) {
                QMessageBox box(this);
                box.setWindowTitle("Item details");
                box.setTextFormat(Qt::PlainText);
                box.setTextInteractionFlags(Qt::TextSelectableByMouse | Qt::TextSelectableByKeyboard);
                box.setText(path + "\n\n" + details);
                box.addButton(QMessageBox::Close);
                auto *copy = box.addButton("Copy path", QMessageBox::ActionRole);
                box.exec();
                if (box.clickedButton() != copy)
                    return;
            }
            QApplication::clipboard()->setText(path);
            status->setText("Copied " + path);
        }
    });
    refresh();
}
