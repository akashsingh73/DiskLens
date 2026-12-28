#include "Window.h"
#include "AnalysisPlot.h"

static const Column onDisk{Allocated, "On Disk", 105}, sizeCol{Logical, "Size", 103},
    fileCol{FileCount, "Files", 74}, folderCol{FolderCount, "Folders", 81},
    percent{Share, "% of Parent", 140}, modified{Modified, "Modified", 150}, kind{Kind, "Kind", 100},
    where{Location, "Location", 290}, change{Change, "Change", 105}, share{Share, "Share", 150};

Row Window::folderRow(int id) const {
    Row r;
    const auto &n = model.nodes[directory(id)];
    r.name = model.name(id);
    r.path = model.path(id);
    r.key = n.key;
    r.id = id;
    r.parent = model.parentId(id);
    r.kind = id < 0 ? "Files" : n.unreadable ? "Partial folder" : "Folder";
    r.allocated = id < 0 ? n.directAllocated : n.allocated;
    r.files = id < 0 ? n.directFiles : n.files;
    r.size = id < 0 ? n.directSize : n.size;
    r.folders = id < 0 ? 0 : n.folders;
    r.hidden = n.hidden;
    r.modified = n.modified;
    if (r.parent >= 0 && model.nodes[r.parent].allocated)
        r.share = double(r.allocated) / model.nodes[r.parent].allocated;
    if (deltas.contains(id)) r.change = deltas[id];
    return r;
}
void Window::displayList(QList<Column> headers, QList<Row> rows, int sort, QString noRows) {
    const int view = search->text().trimmed().isEmpty() ? tabs->currentIndex() : Search;
    table->setAccessibleName(view == Search ? "Search results" : tabs->tabToolTip(view));
    table->setUpdatesEnabled(false);
    table->setSortingEnabled(false);
    proxy.sort(-1);
    listing.set(headers, std::move(rows));
    auto *h = table->horizontalHeader();
    QSettings prefs;
    for (int i = 0; i < headers.size(); ++i) {
        if (auto *old = table->itemDelegateForColumn(i)) {
            table->setItemDelegateForColumn(i, nullptr);
            old->deleteLater();
        }
        h->setSectionResizeMode(i, !i ? QHeaderView::Stretch : QHeaderView::Interactive);
        auto field = headers[i].field;
        table->setColumnHidden(
            i, i && prefs.value(QString("columns/%1/%2").arg(view).arg(field), false).toBool());
        if (i) table->setColumnWidth(i, headers[i].width);
        if (field == Share) table->setItemDelegateForColumn(i, new SizeBar(pref, table));
    }
    h->setSortIndicator(sort, Qt::DescendingOrder);
    table->setSortingEnabled(true);
    table->verticalHeader()->setDefaultSectionSize(view == Ages ? 43 : 28);
    table->scrollToTop();
    table->setUpdatesEnabled(true);
    empty->setText(noRows);
    views->setCurrentWidget(listing.rows.isEmpty() ? static_cast<QWidget *>(empty) : table);
}

void Window::details() {
    const int id = directory(scope);
    const auto &node = model.nodes[id];
    QList<Row> rows;
    if (scope >= 0)
        for (auto child : node.children)
            if (pref.hidden || !model.nodes[child].hidden) rows.append(folderRow(child));
    QList<Column> headers{{Name, "Name", 0}, onDisk, percent, sizeCol, fileCol, folderCol, modified, kind};
    if (!deltas.isEmpty()) headers.insert(2, change);
    if (filesFor == id) {
        for (const auto &file : std::as_const(direct))
            if (pref.hidden || !file.hidden) rows.append(file);
    } else if (!scanning) {
        direct.clear();
        filesFor = id;
        readingFiles = true;
        request("files");
    }
    displayList(headers, std::move(rows), 1, readingFiles ? "Reading files…" : "This folder is empty.");
    showStatus(readingFiles ? "Reading files…"
                            : countText(listing.rows.size()) +
                                  " items  ·  Double-click a folder to open it. Right-click for more.");
}

void Window::showView() {
    if (model.nodes.isEmpty() || updating) return;
    if (readingFiles) {
        filesFor = -1;
        readingFiles = false;
    }
    if (!scanning) ++token;
    int view = tabs->currentIndex();
    plot->hide();
    detailToggle->hide();
    chartBar->setVisible(view == Chart);
    chartChoices->button(0)->parentWidget()->setVisible(view == Chart);
    if (view == Chart || view == Treemap) {
        int id = directory(scope);
        subTitle->setText(model.name(id) + "   " + model.label(id));
        map->display(id, view == Chart);
        views->setCurrentWidget(map);
        showStatus(view == Chart ? "Double-click a section to open it. Right-click for more."
                                 : "Double-click a tile to open it. Right-click for more.");
    } else if (view == Details)
        details();
    else if (scanning) {
        empty->setText("Finishing the scan…");
        views->setCurrentWidget(empty);
    } else
        analysis(view);
}

void Window::runSearch() {
    auto term = search->text().trimmed();
    if (term.isEmpty() || model.nodes.isEmpty() || scanning) return;
    chartBar->hide();
    plot->hide();
    matches.clear();
    for (int i = 1; i < model.nodes.size(); ++i) {
        const auto &n = model.nodes[i];
        if ((pref.hidden || !n.hidden) && n.name.contains(term, Qt::CaseInsensitive))
            matches.append(folderRow(i));
    }
    for (auto obj : summary["topFiles"].toArray()) {
        auto r = Row::file(obj.toObject());
        if ((pref.hidden || !r.hidden) && r.name.contains(term, Qt::CaseInsensitive)) matches.append(r);
    }
    searching = true;
    showMatches();
    request("matches");
}
void Window::showMatches() {
    std::stable_sort(matches.begin(), matches.end(),
                     [](const Row &a, const Row &b) { return a.allocated > b.allocated; });
    QSet<QString> seen;
    QList<Row> result;
    for (const auto &row : std::as_const(matches)) {
        if (seen.contains(row.path)) continue;
        result.append(row);
        seen.insert(row.path);
        if (result.size() >= 500) break;
    }
    matches = std::move(result);
    displayList({{Name, "Search Results", 0}, onDisk, kind, where}, matches, 1,
                searching ? "Searching files…" : "No matching files or folders");
    showStatus(countText(matches.size()) + (matches.size() == 500 ? " largest matches" : " matches") +
               (searching ? "   ·   Searching files…" : ""));
}
void Window::activate(const QModelIndex &index) {
    if (scanning || !index.isValid()) return;
    auto row = listing.rows[proxy.mapToSource(index).row()];
    if (row.id >= 0) {
        if (tabs->currentIndex() >= FileTypes || !search->text().isEmpty()) tabs->setCurrentIndex(Details);
        enter(row.id);
    } else if (row.parent >= 0) {
        if (tabs->currentIndex() == Details && search->text().isEmpty()) {
            preview(row);
            return;
        }
        updating = true;
        tabs->setCurrentIndex(Details);
        updating = false;
        fitTabs();
        filesFor = -1;
        selectPath = row.path;
        enter(row.parent);
    }
}
void Window::analysis(int view) {
    QList<Row> rows;
    const auto &root = model.nodes.first();
    chartBar->show();
    chartChoices->button(0)->parentWidget()->hide();
    QString title;
    if (view == TopFiles) {
        qint64 sum = 0;
        for (auto item : summary["topFiles"].toArray()) {
            auto f = Row::file(item.toObject());
            if (!pref.hidden && f.hidden) continue;
            f.share = root.allocated ? double(f.allocated) / root.allocated : 0;
            sum += f.allocated;
            rows.append(f);
        }
        title = countText(rows.size()) + " largest files   ·   " + pref.bytes(sum);
        displayList({{Name, "Name", 0}, onDisk, sizeCol, share, modified, where}, std::move(rows), 1,
                    "No files found.");
        showStatus("Double-click a file to show it in Details. Right-click for more.");
    } else if (view == FileTypes || view == Ages) {
        const bool ages = view == Ages;
        qint64 old = 0;
        QHash<QString, int> colors;
        for (auto obj : summary[ages ? "ages" : "types"].toArray()) {
            auto group = obj.toObject();
            Row r;
            r.name = group["name"].toString();
            r.allocated = group["allocated"].toInteger();
            r.size = group["size"].toInteger();
            r.files = group["count"].toInteger();
            r.share = root.allocated ? double(r.allocated) / root.allocated : 0;
            if (ages) {
                if (rows.size() >= 5) old += r.allocated;
                r.color = QColor::fromHsvF(.38 * (1. - rows.size() / 7.), .62, .86);
            } else {
                r.kind = fileGroup(r.name);
                if (!colors.contains(r.kind)) colors[r.kind] = int(colors.size());
                r.color = swatch(colors[r.kind]);
            }
            rows.append(r);
        }
        qint64 groupBytes = 0;
        for (const auto &r : std::as_const(rows))
            groupBytes += r.allocated;
        for (auto &r : rows)
            r.share = groupBytes ? double(r.allocated) / groupBytes : 0;
        if (!ages) {
            plot->types(rows, typeFilter);
            if (!typeFilter.isEmpty()) {
                rows.removeIf([this](const Row &r) { return r.kind != typeFilter; });
                detailToggle->setText("Show all types");
                detailToggle->show();
            }
        }
        title = ages ? pref.bytes(old) + " unchanged for at least a year"
                     : countText(rows.size()) + " file types in this scan";
        QList<Column> cols{{Name, ages ? "Last Modified" : "Extension", 0}, onDisk, share, sizeCol, fileCol};
        if (!ages)
            cols.insert(1, {Kind, "Group", 160});
        else
            cols[2].width = qBound(150, views->width() - 510, 500);
        displayList(cols, std::move(rows), ages ? -1 : 2, "No files found.");
        showStatus(ages ? "Age is based on the last modification date."
                        : "Click a group or slice to filter the extensions below.");
    } else if (view == History) {
        title = countText(history.size()) + " scans of " + root.name;
        if (history.size() > 1) title += "   ·   " + countText(changes.size()) + " changed folders";
        plot->timeline(history);
        if (!changes.isEmpty()) {
            detailToggle->setText(showScans ? "Show Changes" : "Show Scans");
            detailToggle->show();
        }
        if (!changes.isEmpty() && !showScans) {
            displayList({{Name, "Folder", 0}, change, onDisk, {Note, "Status", 165}, where}, changes);
            showStatus("Largest changes since the previous scan. Comparison covers up to 512 folders in the "
                       "first four levels.");
        } else {
            for (int i = history.size() - 1; i >= 0; --i) {
                auto h = history[i].toObject();
                Row r;
                r.name = shortTime(h["time"].toInteger());
                r.color = swatch(0);
                r.size = h["size"].toInteger();
                r.allocated = h["allocated"].toInteger();
                r.files = h["files"].toInt();
                r.folders = h["folders"].toInt();
                if (i > 0) r.change = r.allocated - history[i - 1].toObject()["allocated"].toInteger();
                rows.append(r);
            }
            displayList({{Name, "Scanned", 0}, onDisk, change, sizeCol, fileCol, folderCol}, rows);
            showStatus(history.size() == 1 ? "Scan this folder again to compare changes."
                       : changes.isEmpty() ? "No changes in the tracked folder sizes."
                                           : "Recorded sizes for this folder.");
        }
    } else {
        qint64 bytes = 0;
        QSet<int> inside;
        for (int i = 1; i < model.nodes.size(); ++i) {
            const auto &b = model.nodes[i];
            if (inside.contains(b.parent)) {
                inside.insert(i);
                continue;
            }
            auto name = b.name.toLower();
            QString why;
            if (name == "node_modules")
                why = "Installed JavaScript dependencies";
            else if (name == "__pycache__")
                why = "Python bytecode cache";
            else if (name == ".cache" || name == ".npm" || name == "npm-cache" || name == ".gradle")
                why = "Application or build cache";
            else if (name == "deriveddata" || name == ".build")
                why = "Build products";
            else if (name == "downloads")
                why = "Review previous downloads";
            else if (name == "temp" || name == "tmp")
                why = "Review temporary files";
            else if (name == ".trash" || name == "$recycle.bin" || name == "trash")
                why = "Review items in the trash";
            if (why.isEmpty() || !b.allocated) continue;
            inside.insert(i);
            Row r = folderRow(i);
            r.note = why;
            r.share = root.allocated ? double(r.allocated) / root.allocated : 0;
            bytes += r.allocated;
            rows.append(r);
        }
        title = pref.bytes(bytes) + " in " + countText(rows.size()) + " places to review";
        displayList({{Name, "Folder", 0}, onDisk, share, {Note, "Why review it", 245}, where}, rows, 1,
                    "No common cache or download folders found in this scan.");
        showStatus("Review the contents before removing anything. Double-click a folder to open it.");
    }
    subTitle->setText(title);
}
