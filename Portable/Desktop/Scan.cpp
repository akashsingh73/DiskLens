#include "Window.h"

void Window::stop() {
    scanning = false;
    searchTimer.stop();
    if (!process) return;
    process->disconnect(this);
    if (process->state() != QProcess::NotRunning) {
        process->kill();
        process->waitForFinished(1000);
    }
    process->deleteLater();
    process = nullptr;
}

void Window::welcome(QString text) {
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
    search->setEnabled(false);
    recent->setEnabled(true);
    refreshRecent();
}

void Window::scan(QString path) {
    restorePath = (!scanning && !model.nodes.isEmpty() && rootPath == path) ? model.path(scope) : QString();
    stop();
    scanning = true;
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
    selectPath.clear();
    showScans = false;
    typeFilter.clear();
    listing.set({}, {});
    map->display(0, false);
    rootPath = path;
    search->clear();
    search->setEnabled(false);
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
    setWindowTitle(native(path) + " — DiskLens");
    updating = false;
    elapsed.start();
    process = new QProcess(this);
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
    QString exe = QApplication::applicationDirPath() + "/disklens-scan";
#ifdef Q_OS_WIN
    exe += ".exe";
#endif
    process->start(exe, {"--serve", "--top", QString::number(pref.limit), "--", path});
}

void Window::request(QString op, int offset) {
    if (!process) return;
    QJsonObject req{{"op", op},
                    {"id", directory(scope)},
                    {"query", search->text().trimmed()},
                    {"offset", offset},
                    {"token", token}};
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
        if (!p.contains("branches")) return;
        QList<Branch> preview;
        auto root = Outline::decode(p);
        root.name = QDir(rootPath).dirName();
        preview.append(root);
        for (auto item : p["branches"].toArray()) {
            auto branch = Outline::decode(item.toObject());
            branch.parent = 0;
            preview[0].size += branch.size;
            preview.append(branch);
        }
        model.root = rootPath;
        model.replace(std::move(preview));
        sidePages->setCurrentIndex(1);
        mainPages->setCurrentIndex(1);
        tree->expand(model.item(0));
        updateSummary();
        setPath();
        showView();
        showStatus("Scanning  ·  " + native(p["reading"].toString()));
        return;
    }
    if (op == "ready") {
        summary = event["summary"].toObject();
        rootPath = summary["root"].toObject()["path"].toString();
        duration = elapsed.elapsed();
        ++token;
        request("outline");
        return;
    }
    if (event["token"].toInt(-1) != token) return;
    if (op == "outline") {
        for (auto item : event["branches"].toArray()) {
            auto branch = Outline::decode(item.toObject());
            if ((pending.isEmpty() && branch.parent != -1) ||
                (!pending.isEmpty() && (branch.parent < 0 || branch.parent >= pending.size()))) {
                stop();
                welcome("The scanner returned an invalid folder hierarchy.");
                return;
            }
            pending.append(std::move(branch));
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
        if (tabs->currentIndex() == Details && search->text().trimmed().isEmpty()) {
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
    } else if (op == "matches") {
        for (auto item : event["files"].toArray()) {
            auto f = Row::file(item.toObject());
            if (pref.hidden || !f.hidden) matches.append(f);
        }
        int next = event["next"].toInt(-1);
        searching = next >= 0;
        showMatches();
        if (searching) request("matches", next);
    } else if (op == "error")
        showStatus(event["error"].toString());
}

void Window::finishedScan() {
    if (pending.isEmpty()) {
        stop();
        welcome("No scan result.");
        return;
    }
    updating = true;
    scanning = false;
    model.root = rootPath;
    model.replace(std::move(pending));
    pending.clear();
    action->setText("Rescan");
    action->setIcon(glyph(RefreshIcon, pref.muted()));
    action->setToolTip("Rescan (Ctrl+R)");
    scanButton->setEnabled(true);
    search->setEnabled(true);
    restore->setVisible(!trashHistory.isEmpty());
    sidePages->setCurrentIndex(1);
    mainPages->setCurrentIndex(1);
    setWindowTitle((model.nodes.first().name.isEmpty() ? native(rootPath) : model.nodes.first().name) +
                   " — DiskLens");
    tree->expand(model.item(0));
    tree->setFocus();
    remember();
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
    scanTime->setText(scanning ? "Scanning…"
                               : "Scanned in " + QLocale().toString(duration / 1000., 'f', 1) + " s");
    total->setText(pref.bytes(root.allocated, true));
    total->setToolTip(pref.bytes(root.size, true) + " logical size");
    fileCount->setText(countText(root.files) + (root.files == 1 ? " file" : " files"));
    folderCount->setText(countText(root.folders) + (root.folders == 1 ? " folder" : " folders"));
    difference->setVisible(!scanning && deltas.contains(0));
    if (deltas.contains(0)) {
        auto delta = deltas.value(0);
        difference->setText((delta >= 0 ? QString("+") : QString()) + pref.bytes(delta, true) +
                            " since last scan  ›");
    }
    QStorageInfo volume(rootPath);
    auto capacity = volume.bytesTotal();
    disk->setRange(0, scanning ? 0 : 10000);
    disk->setValue(capacity > 0 ? qBound(0, int(root.allocated * 10000. / capacity), 10000) : 0);
    if (!scanning && capacity > 0) {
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
    diskInfo->setText("This scan   ·   " + text);
    diskInfo->setToolTip(text);
    auto skipped = summary["skipped"].toInt(), errors = summary["metadataErrors"].toInt();
    auto links = summary["duplicateLinks"].toInt();
    QStringList issues;
    if (root.unreadable) issues << countText(root.unreadable) + " unreadable folders";
    if (skipped) issues << countText(skipped) + " skipped";
    if (errors) issues << countText(errors) + " metadata errors";
    if (links) issues << countText(links) + " extra links counted once";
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
