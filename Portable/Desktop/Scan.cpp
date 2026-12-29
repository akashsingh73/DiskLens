#include "Window.h"
#include "LibraryPane.h"

static QString scannerPath() {
    QString path = QApplication::applicationDirPath() + "/disklens-scan";
#ifdef Q_OS_WIN
    path += ".exe";
#endif
    return path;
}

static bool appendBranches(QList<Branch> &dest, const QJsonArray &data) {
    for (auto item : data) {
        auto branch = Outline::decode(item.toObject());
        if (dest.isEmpty() ? branch.parent != -1 : branch.parent < 0 || branch.parent >= dest.size())
            return false;
        dest.append(std::move(branch));
    }
    return true;
}

void Window::stop() {
    cancelRefresh();
    scanning = false;
    tick.stop();
    searchTimer.stop();
    if (!process) return;
    process->disconnect(this);
    if (process->state() != QProcess::NotRunning) {
        process->kill();
        process->waitForFinished(1000);
    }
    process->deleteLater();
    process = nullptr;
    inventoryStage.reset();
}

void Window::welcome(QString text) {
    cancelRefresh();
    tick.stop();
    scanning = false;
    sidePages->setCurrentIndex(0);
    mainPages->setCurrentIndex(0);
    title->setText("See what’s using your disk");
    message->setText(text);
    targets->show();
    progress->hide();
    scanButton->setEnabled(true);
    action->setText("Rescan");
    action->setIcon(glyph(RefreshIcon, pref.muted()));
    for (auto *b : {action, back, forward, up})
        b->setEnabled(false);
    closeSearch();
    searchButton->setEnabled(false);
    recent->setEnabled(true);
    refreshRecent();
    updateWorkspace();
}

void Window::scan(QString path) {
    restorePath = (!scanning && !model.nodes.isEmpty() && rootPath == path) ? model.path(scope) : QString();
    stop();
    scanning = true;
    incomplete = stopping = false;
    reading.clear();
    lastUpdate = 0;
    estimate = previousSize(path);
    updating = true;
    restore->setVisible(false);
    scope = 0;
    location = 0;
    filesFor = -1;
    readingFiles = false;
    searching = false;
    pending.clear();
    model.replace({});
    direct.clear();
    matches.clear();
    navigation.clear();
    changes.clear();
    deltas.clear();
    summary = {};
    history = {};
    baseline = {};
    baseRoot.clear();
    baseTime = 0;
    selectPath.clear();
    showScans = false;
    typeFilter.clear();
    listView = -1;
    listing.set({}, {});
    map->display(0, false);
    rootPath = path;
    closeSearch();
    searchButton->setEnabled(false);
    for (auto *b : {back, forward, up, scanButton})
        b->setEnabled(false);
    targets->hide();
    progress->show();
    recent->setEnabled(false);
    action->setIcon(glyph(StopIcon, pref.muted()));
    action->setText("Stop");
    action->setEnabled(true);
    action->setToolTip("Stop scanning (Ctrl+.)");
    title->setText("Scanning…");
    message->setText(native(path));
    sidePages->setCurrentIndex(0);
    mainPages->setCurrentIndex(0);
    showWorkspace(true);
    updating = false;
    elapsed.start();
    tick.start();
    process = new QProcess(this);
    beginInventory(process);
    connectScanner();
    process->start(scannerPath(), {"--serve", "--live", "--top", QString::number(pref.limit), "--", path});
}
void Window::beginInventory(QProcess *helper) {
    scanStarted = QDateTime::currentMSecsSinceEpoch();
    inventoryStage = library->beginScan();
    auto env = QProcessEnvironment::systemEnvironment();
    env.remove("DISKLENS_SCAN_STAGE");
    if (inventoryStage->isValid()) env.insert("DISKLENS_SCAN_STAGE", inventoryStage->filePath("entries"));
    helper->setProcessEnvironment(env);
}
void Window::saveInventory() {
    const int gaps = summary["root"].toObject()["unreadable"].toInt() + summary["cloudFolders"].toInt() +
                     summary["metadataErrors"].toInt() + summary["skipped"].toInt();
    library->saveInventory(std::move(inventoryStage), rootPath, scanStarted, gaps);
}
void Window::connectScanner() {
    connect(process, &QProcess::readyReadStandardOutput, this, [this] {
        while (process && process->canReadLine()) {
            auto event = QJsonDocument::fromJson(process->readLine()).object();
            if (event.isEmpty()) {
                stop();
                welcome("The scanner returned an invalid response.");
                return;
            }
            receive(event);
        }
    });
    connect(process, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        if (error == QProcess::FailedToStart) welcome("Keep disklens-scan next to the DiskLens application.");
    });
    connect(process, &QProcess::finished, this, [this] {
        auto reason = QString::fromUtf8(process->readAllStandardError()).trimmed();
        welcome(reason.isEmpty() ? "The scanner stopped. Choose a folder to try again." : reason);
    });
}

void Window::request(QString op, int offset) {
    if (!process) return;
    QJsonObject req{{"op", op},
                    {"id", directory(scope)},
                    {"query", op == "matches" ? search->text().trimmed() : QString()},
                    {"offset", offset},
                    {"logical", pref.mode == Size},
                    {"hidden", pref.hidden},
                    {"token", op == "matches" ? searchToken : token}};
    process->write(QJsonDocument(req).toJson(QJsonDocument::Compact) + '\n');
}

void Window::receive(const QJsonObject &event) {
    const auto op = event["event"].toString();
    if (op == "progress") {
        auto p = event["progress"].toObject();
        QString stats = countText(p["files"].toInteger()) + " files  ·  " +
                        countText(p["folders"].toInteger()) + " folders  ·  " +
                        pref.bytes(p["allocated"].toInteger());
        message->setText(stats + "\n" + native(p["reading"].toString()));
        liveProgress(p);
        return;
    }
    if (op == "ready") {
        summary = event["summary"].toObject();
        rootPath = summary["root"].toObject()["path"].toString();
        incomplete = stopping || event["summary"].toObject()["incomplete"].toBool();
        duration = elapsed.elapsed();
        ++token;
        request("outline");
        return;
    }
    if (op == "matches") {
        if (event["token"].toInt() != searchToken || !searchPanel->isVisible()) return;
        for (auto item : event["files"].toArray())
            matches.append(Row::file(item.toObject()));
        fileHits += event["count"].toInt();
        searchOffset = event["next"].toInt(-1);
        searching = searchOffset >= 0;
        showMatches();
        if (searching) request("matches", searchOffset);
        return;
    }
    if (event["token"].toInt(-1) != token) return;
    if (op == "outline") {
        if (!appendBranches(pending, event["branches"].toArray())) {
            stop();
            welcome("The scanner returned an invalid folder hierarchy.");
            return;
        }
    } else if (op == "complete")
        finishedScan();
    else if (op == "files") {
        QList<Row> batch;
        for (auto item : event["files"].toArray()) {
            Row f = Row::file(item.toObject());
            const auto total = model.nodes[directory(scope)].allocated;
            f.share = total ? double(f.allocated) / total : 0;
            direct.append(f);
            if (pref.hidden || !f.hidden) batch.append(f);
        }
        if (tabs->currentIndex() == Details) {
            listing.append(std::move(batch));
            if (!listing.rows.isEmpty()) views->setCurrentWidget(table);
        }
        if (event.contains("next")) {
            readingFiles = false;
            if (tabs->currentIndex() == Details) {
                if (listing.rows.isEmpty()) {
                    empty->setText("This folder is empty.");
                    views->setCurrentWidget(empty);
                }
                showStatus(event.contains("error")
                               ? event["error"].toString()
                               : countText(listing.rows.size()) +
                                     " items  ·  Double-click a folder to open it. Right-click for more.");
                if (!selectPath.isEmpty()) {
                    for (int i = 0; i < listing.rows.size(); ++i)
                        if (listing.rows[i].path == selectPath) {
                            auto index = proxy.mapFromSource(listing.index(i, 0));
                            table->setCurrentIndex(index);
                            table->scrollTo(index);
                            break;
                        }
                    selectPath.clear();
                }
            }
        } else
            showStatus("Reading " + countText(direct.size()) + " files…");
    } else if (op == "error")
        showStatus(event["error"].toString());
}

void Window::finishedScan() {
    if (pending.isEmpty()) {
        stop();
        welcome("No scan result.");
        return;
    }
    const auto expanded = expandedFolders();
    if (!model.nodes.isEmpty() && scope && restorePath.isEmpty()) restorePath = model.path(scope);
    updating = true;
    tick.stop();
    scanning = false;
    incomplete = incomplete || stopping;
    stopping = false;
    action->setEnabled(true);
    model.root = rootPath;
    model.replace(std::move(pending));
    pending.clear();
    action->setText("Rescan");
    action->setIcon(glyph(RefreshIcon, pref.muted()));
    action->setToolTip("Rescan (Ctrl+R)");
    scanButton->setEnabled(true);
    searchButton->setEnabled(true);
    syncUndo();
    sidePages->setCurrentIndex(1);
    mainPages->setCurrentIndex(1);
    if (!incomplete) saveInventory();
    else inventoryStage.reset();
    updateWorkspace();
    restoreExpanded(expanded);
    if (inScanner()) tree->setFocus();
    if (!incomplete) remember();
    updateSummary();
    int id = 0;
    if (restorePath != rootPath && !restorePath.isEmpty()) {
        QStringList names = QDir(rootPath).relativeFilePath(restorePath).split('/');
        for (const auto &name : names) {
            int child = -1;
            for (auto c : model.nodes[id].children)
                if (model.nodes[c].name == name) {
                    child = c;
                    break;
                }
            if (child < 0) break;
            id = child;
        }
    }
    updating = false;
    enter(id);
    if (!incomplete && pref.readCloud && summary["cloudFolders"].toInt() > 0) refreshInPlace(true);
    QTimer::singleShot(0, this, [this] {
        fitTabs();
        setPath();
    });
}
void Window::updateSummary() {
    const auto &root = model.nodes.first();
    QString name = root.name.isEmpty() ? native(rootPath) : root.name;
    scanName->setText(fontMetrics().elidedText(name, Qt::ElideMiddle, qMax(190, sidePages->width() - 96)));
    scanName->setToolTip(native(rootPath).toHtmlEscaped());
    liveStrip->setVisible(scanning);
    scanTime->setStyleSheet(incomplete ? "color:#d48421;" : "");
    auto deferred = summary["cloudFolders"].toInt();
    cloudAction->setVisible(!scanning && !incomplete && deferred > 0);
    cloudAction->setEnabled(!replacement || readingCloud);
    cloudAction->setText(readingCloud ? "Reading cloud folders…   Stop"
                                      : countNoun(deferred, "cloud folder") + "   Read Now");
    scanTime->setText(incomplete ? "Stopped early. Totals are incomplete."
                      : scanning ? "Scanning…"
                                 : "Scanned in " + QLocale().toString(duration / 1000., 'f', 1) + " s");
    total->setText(pref.bytes(root.allocated));
    total->setToolTip(pref.bytes(root.size, true) + " logical size");
    fileCount->setText(countNoun(root.files, "file"));
    folderCount->setText(countNoun(root.folders, "folder"));
    difference->setVisible(!scanning && deltas.contains(0));
    if (deltas.contains(0)) {
        auto delta = deltas.value(0);
        difference->setText((delta >= 0 ? QString("+") : QString()) + pref.bytes(delta, true) + " since " +
                            shortTime(baseTime) + "  ›");
    }
    QStorageInfo volume(rootPath);
    auto capacity = volume.bytesTotal();
    disk->setRange(0, 10000);
    disk->setValue(capacity > 0 ? qBound(0, int(root.allocated * 10000. / capacity), 10000) : 0);
    if (capacity > 0) {
        double used = qBound(0., 1. - double(volume.bytesAvailable()) / capacity, 1.);
        QString middle = pref.dark ? "#646973" : "#c7c9cf";
        if (used > .0001 && used < 1.)
            disk->setStyleSheet(QString("QProgressBar {background:qlineargradient(x1:0,y1:0,x2:1,y2:0,stop:0 "
                                        "%1,stop:%2 %1,stop:%3 %4,stop:1 %4);}")
                                    .arg(middle, QString::number(used - .0001, 'f', 5),
                                         QString::number(used, 'f', 5), pref.track().name()));
    } else
        disk->setStyleSheet({});
    auto text = capacity > 0
                    ? pref.bytes(volume.bytesAvailable(), true) + " free of " + pref.bytes(capacity, true)
                    : pref.bytes(root.size, true) + " logical size";
    legend->setVisible(capacity > 0);
    legend->setText(
        QString("<span style='color:%1'>●</span> This scan  &nbsp; <span style='color:%2'>●</span> Other")
            .arg(pref.accent().name(), pref.dark ? "#999ca2" : "#b4b6bc"));
    diskInfo->setText(text);
    disk->setToolTip("This scan  " + pref.bytes(root.allocated) + "   ·   Other  " +
                     pref.bytes(qMax<qint64>(0, capacity - volume.bytesAvailable() - root.allocated)) +
                     "   ·   " + text);
    diskInfo->setToolTip(text);
    auto skipped = summary["skipped"].toInt(), errors = summary["metadataErrors"].toInt();
    auto links = summary["duplicateLinks"].toInt();
    QStringList issues;
    if (root.unreadable) issues << countText(root.unreadable) + " unreadable folders";
    if (skipped) issues << countText(skipped) + " skipped";
    if (errors) issues << countText(errors) + " metadata errors";
    if (links) issues << countNoun(links, "extra hard link") + " counted once";
    issuePanel->setVisible(!issues.isEmpty());
    scanIssue->setText(issues.join("  ·  "));
}
void Window::issues() {
    QDialog d(this);
    d.setWindowTitle("Scan details");
    d.resize(550, 360);
    QVBoxLayout l(&d);
    auto *summaryText = new QLabel(scanIssue->text());
    summaryText->setWordWrap(true);
    l.addWidget(summaryText);
    auto *list = new QListWidget;
    for (int i = 0; i < model.nodes.size(); ++i) {
        const auto &node = model.nodes[i];
        int below = 0;
        for (int child : node.children)
            below += model.nodes[child].unreadable;
        if (node.unreadable <= below) continue;
        auto *row = new QListWidgetItem(native(model.path(i)), list);
        row->setData(Qt::UserRole, i);
    }
    if (list->count())
        l.addWidget(list);
    else {
        delete list;
        auto *explain = new QLabel(
            "DiskLens counts an object with multiple hard links once. Other volumes, junctions and offline "
            "placeholders can be skipped. Files without readable metadata may be missing from totals.");
        explain->setWordWrap(true);
        l.addWidget(explain);
    }
    auto *box = new QDialogButtonBox(QDialogButtonBox::Close);
    l.addWidget(box);
    connect(box, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    d.exec();
}

void Window::makeLiveStrip() {
    liveStrip = new QFrame;
    liveStrip->setObjectName("liveStrip");
    auto *l = new QVBoxLayout(liveStrip);
    l->setContentsMargins(0, 0, 0, 0);
    l->setSpacing(3);
    auto *line = new QHBoxLayout;
    liveMeter = new QProgressBar;
    liveMeter->setTextVisible(false);
    liveMeter->setFixedHeight(6);
    auto *cancel = new QPushButton;
    cancel->setObjectName("plain");
    cancel->setToolTip("Stop and keep results (Ctrl+.)");
    cancel->setAccessibleName("Stop scanning");
    cancel->setIcon(glyph(StopIcon, pref.muted()));
    connect(cancel, &QPushButton::clicked, action, &QPushButton::click);
    line->addWidget(liveMeter, 1);
    line->addWidget(cancel);
    l->addLayout(line);
    auto *stats = new QHBoxLayout;
    livePhase = new QLabel;
    liveTime = new QLabel;
    livePath = new QLabel;
    for (auto *item : {livePhase, livePath, liveTime}) {
        item->setObjectName("muted");
        item->setTextFormat(Qt::PlainText);
        if (item != liveTime) item->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    }
    stats->addWidget(livePhase, 1);
    stats->addWidget(liveTime);
    l->addLayout(stats);
    l->addWidget(livePath);
    liveStrip->hide();
}
QList<int> Window::expandedFolders() const {
    QList<int> result;
    for (auto i = model.item(0); i.isValid(); i = tree->indexBelow(i))
        if (tree->isExpanded(i)) result.append(Outline::id(i));
    return result;
}
void Window::restoreExpanded(const QList<int> &expanded) {
    tree->expand(model.item(0));
    for (auto id : expanded)
        if (id > 0 && id < model.nodes.size()) tree->expand(model.item(id));
}

void Window::displayProgress() {
    if (!scanning || model.nodes.isEmpty()) return;
    qint64 s = elapsed.elapsed() / 1000;
    liveTime->setText(QString("%1:%2").arg(s / 60).arg(s % 60, 2, 10, QChar('0')));
    const auto &root = model.nodes.first();
    liveMeter->setRange(0, estimate > 0 ? 100 : 0);
    int value = estimate ? qBound(0, int(100. * root.allocated / estimate), 99) : 0;
    if (estimate > 0) liveMeter->setValue(value);
    QString stats =
        (estimate > 0 ? QString("About %1 % · ").arg(value) : QString()) + countNoun(root.files, "file");
    if (stopping)
        stats = "Stopping…";
    else if (elapsed.elapsed() - lastUpdate > 3500)
        stats = "Waiting for the filesystem…";
    livePhase->setText(stats);
    QString relative = native(QDir(rootPath).relativeFilePath(reading));
    livePath->setText(livePath->fontMetrics().elidedText(
        relative == "." ? root.name : relative, Qt::ElideMiddle, qMax(220, sidePages->width() - 48)));
    livePath->setToolTip(native(reading).toHtmlEscaped());
}
void Window::liveProgress(const QJsonObject &p) {
    reading = p["reading"].toString();
    lastUpdate = elapsed.elapsed();
    const auto rows = p["branches"].toArray();
    if (rows.isEmpty()) {
        displayProgress();
        return;
    }
    bool first = model.nodes.isEmpty();
    auto expanded = expandedFolders();
    int y = tree->verticalScrollBar()->value();
    model.root = rootPath;
    updating = true;
    if (!model.applyBatch(rows)) {
        updating = false;
        stop();
        welcome("The scanner returned an invalid folder hierarchy.");
        return;
    }
    if (first) {
        sidePages->setCurrentIndex(1);
        mainPages->setCurrentIndex(1);
        navigation = {0};
        if (!estimate) {
            QStorageInfo volume(rootPath);
            if (volume.isValid() && volume.rootPath() == rootPath)
                estimate = qMax<qint64>(0, volume.bytesTotal() - volume.bytesFree());
        }
    }
    restoreExpanded(expanded);
    tree->setCurrentIndex(model.item(scope));
    tree->verticalScrollBar()->setValue(y);
    updating = false;
    updateSummary();
    displayProgress();
    setPath();
    showView();
    showStatus("Scanning  ·  " + native(reading));
}

void Window::stopKeepingResults() {
    if (!process || model.nodes.isEmpty()) {
        stop();
        welcome("Scan stopped.");
        return;
    }
    if (stopping) return;
    stopping = true;
    action->setEnabled(false);
    process->write("stop\n");
    displayProgress();
    // If a drive blocks a system call, keep the last usable tree. The
    // stopped helper cannot answer file queries or authorize changes.
    QTimer::singleShot(2000, process, [this] {
        if (!scanning || !stopping) return;
        stop();
        incomplete = true;
        action->setText("Rescan");
        action->setIcon(glyph(RefreshIcon, pref.muted()));
        action->setToolTip("Rescan (Ctrl+R)");
        action->setEnabled(true);
        scanButton->setEnabled(true);
        updateWorkspace();
        updateSummary();
        showView();
        showStatus("Stopped early. Rescan to see all files.");
    });
}

// Keep the previous helper available for navigation and searches until the
// new counts, rankings and folder identifiers are ready to switch together.
void Window::refreshInPlace(bool cloud) {
    if (scanning || replacement || model.nodes.isEmpty()) return;
    replacement = new QProcess(this);
    readingCloud = cloud;
    pending.clear();
    nextSummary = {};
    action->setEnabled(false);
    action->setText("Updating…");
    restore->setEnabled(false);
    updateSummary();
    auto failed = [this] {
        if (!readingCloud) incomplete = true;
        cancelRefresh();
        showStatus("Couldn't update these results. Rescan to see current sizes.");
    };
    connect(replacement, &QProcess::errorOccurred, this, failed);
    connect(replacement, &QProcess::finished, this, failed);
    connect(replacement, &QProcess::readyReadStandardOutput, this, [this, failed] {
        while (replacement && replacement->canReadLine()) {
            const auto e = QJsonDocument::fromJson(replacement->readLine()).object();
            const auto op = e["event"].toString();
            if (op == "progress") continue;
            if (op == "ready") {
                nextSummary = e["summary"].toObject();
                if (nextSummary["root"].toObject()["path"].toString() != rootPath ||
                    nextSummary["incomplete"].toBool())
                    return failed();
                replacement->write("{\"op\":\"outline\",\"token\":0}\n");
            } else if (op == "outline") {
                if (!appendBranches(pending, e["branches"].toArray())) return failed();
            } else if (op == "complete") {
                if (pending.isEmpty() || pending.front().key != model.nodes.front().key) return failed();
                applyRefresh();
                return;
            } else
                return failed();
        }
    });
    beginInventory(replacement);
    QStringList args{"--serve", "--live", "--top", QString::number(pref.limit)};
    if (cloud || summary["includedCloud"].toBool()) args << "--cloud";
    replacement->start(scannerPath(), args << "--" << rootPath);
}
void Window::cancelRefresh() {
    if (!replacement) return;
    auto *old = std::exchange(replacement, nullptr);
    old->disconnect(this);
    old->kill();
    old->waitForFinished(1000);
    old->deleteLater();
    inventoryStage.reset();
    readingCloud = false;
    pending.clear();
    nextSummary = {};
    action->setText("Rescan");
    action->setEnabled(true);
    restore->setEnabled(true);
    updateSummary();
    if (tabs->currentIndex() == Suggestions) showView();
}
void Window::applyRefresh() {
    const auto expanded = expandedFolders();
    // IDs are assigned in scan order. Remap by stable directory identity,
    // falling back to the nearest surviving parent for a removed folder.
    QHash<QString, int> ids;
    for (int i : expanded)
        ids.insert(model.nodes[directory(i)].key, -1);
    for (int i : navigation)
        for (int d = directory(i); d >= 0 && !ids.contains(model.nodes[d].key); d = model.nodes[d].parent)
            ids.insert(model.nodes[d].key, -1);
    for (int i = 0; i < pending.size(); ++i) {
        auto it = ids.find(pending[i].key);
        if (it != ids.end()) it.value() = i;
    }
    auto remap = [&](int i) {
        for (int d = directory(i); d >= 0; d = model.nodes[d].parent) {
            auto found = ids.value(model.nodes[d].key, -1);
            if (found >= 0)
                return i < -1 && d == directory(i) && pending[found].directFiles ? looseId(found) : found;
        }
        return 0;
    };
    QList<int> reopen;
    for (int i : expanded)
        reopen.append(remap(i));
    for (auto &id : navigation)
        id = remap(id);
    int target = remap(scope);
    int y = tree->verticalScrollBar()->value();
    int scroll = views->currentWidget() == table ? table->verticalScrollBar()->value() : 0;
    bool reopenSearch = searchPanel->isVisible();
    updating = true;
    searchTimer.stop();
    ++token;
    if (process) {
        process->disconnect(this);
        process->kill();
        process->waitForFinished(1000);
        process->deleteLater();
    }
    process = std::exchange(replacement, nullptr);
    process->disconnect(this);
    connectScanner();
    summary = std::exchange(nextSummary, {});
    saveInventory();
    model.replace(std::move(pending));
    pending.clear();
    filesFor = -1;
    readingFiles = searching = false;
    direct.clear();
    matches.clear();
    recordChanges();
    if (readingCloud) updateSnapshot();
    readingCloud = false;
    restoreExpanded(reopen);
    action->setEnabled(true);
    action->setText("Rescan");
    syncUndo();
    restore->setEnabled(true);
    updateSummary();
    updating = false;
    enter(target, false);
    tree->verticalScrollBar()->setValue(y);
    if (reopenSearch)
        openSearch();
    else if (views->currentWidget() == table)
        table->verticalScrollBar()->setValue(scroll);
}
