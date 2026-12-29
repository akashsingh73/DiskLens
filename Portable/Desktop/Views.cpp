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
    r.kind = id < 0         ? "Files"
             : n.cloud      ? "Cloud folder"
             : n.pending    ? "Waiting"
             : n.unreadable ? "Partial folder"
                            : "Folder";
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
// Stretch the leading column into spare space, but scroll instead of
// squeezing names down to the header's 72-pixel minimum for numeric fields.
void Window::fitNameColumn() {
    auto *h = table->horizontalHeader();
    if (listView < 0 || !h->count()) return;
    const int other = h->length() - h->sectionSize(0);
    h->resizeSection(0, qMax(180, table->viewport()->width() - other));
}

void Window::displayList(QList<Column> headers, QList<Row> rows, int sort, QString noRows) {
    listView = -1;
    const int view = tabs->currentIndex();
    table->setAccessibleName(tabs->tabToolTip(view));
    table->setUpdatesEnabled(false);
    table->setSortingEnabled(false);
    proxy.sort(-1);
    listing.set(headers, std::move(rows));
    auto *h = table->horizontalHeader();
    QSettings prefs;
    auto sortKey = QString("sort/%1/").arg(view);
    auto fieldToSort = prefs.value(sortKey + "field", -1).toInt();
    auto direction = Qt::DescendingOrder;
    for (int i = 0; i < headers.size(); ++i) {
        if (auto *old = table->itemDelegateForColumn(i)) {
            table->setItemDelegateForColumn(i, nullptr);
            old->deleteLater();
        }
        h->setSectionResizeMode(i, !i ? QHeaderView::Fixed : QHeaderView::Interactive);
        auto field = headers[i].field;
        table->setColumnHidden(
            i, i && prefs.value(QString("columns/%1/%2").arg(view).arg(field), false).toBool());
        if (i)
            table->setColumnWidth(
                i,
                qBound(72, prefs.value(QString("width/%1/%2").arg(view).arg(field), headers[i].width).toInt(),
                       4096));
        if (int(field) == fieldToSort && !table->isColumnHidden(i)) {
            sort = i;
            direction =
                prefs.value(sortKey + "ascending", false).toBool() ? Qt::AscendingOrder : Qt::DescendingOrder;
        }
        if (field == Share) table->setItemDelegateForColumn(i, new SizeBar(pref, table));
    }
    h->setSortIndicator(sort, direction);
    table->setSortingEnabled(true);
    table->verticalHeader()->setDefaultSectionSize(view == Ages ? 43 : 28);
    table->scrollToTop();
    listView = view;
    fitNameColumn();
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
    if (!deltas.isEmpty()) {
        // Share the cost of Change across the default widths. Explicit
        // user widths still win in displayList, keyed by field, not index.
        headers = {{Name, "Name", 0}, {Allocated, "On Disk", 92}, {Change, "Change", 90},
                   {Share, "% of Parent", 110}, {Logical, "Size", 88}, {FileCount, "Files", 72},
                   {FolderCount, "Folders", 76}, {Modified, "Modified", 134}, {Kind, "Kind", 86}};
    }
    if (filesFor == id) {
        for (const auto &file : std::as_const(direct))
            if (pref.hidden || !file.hidden) rows.append(file);
    } else if (!scanning && process && !node.pending && !node.cloud) {
        direct.clear();
        filesFor = id;
        readingFiles = true;
        request("files");
    }
    QString placeholder = node.pending   ? "This folder hasn’t been scanned yet."
                          : node.cloud   ? "This folder is in the cloud. Choose Read Now to see its contents."
                          : readingFiles ? "Reading files…"
                                         : "This folder is empty.";
    displayList(headers, std::move(rows), 1, placeholder);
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
    changeSummary->hide();
    detailToggle->hide();
    chartIcon->setPixmap(glyph(Glyph(view), pref.accent()).pixmap(16, 16));
    chartBar->setVisible(view == Chart);
    chartChoices->button(0)->parentWidget()->setVisible(view == Chart);
    if (view == Chart || view == Treemap) {
        int id = directory(scope);
        subTitle->setText(model.name(id) + "   " + model.label(id));
        map->display(id, view == Chart);
        views->setCurrentWidget(map);
        showStatus(view == Chart ? "Click a section or legend row to open it. Right-click for more."
                                 : "Double-click a tile to open it. Right-click for more.");
    } else if (view == Details)
        details();
    else if (scanning) {
        empty->setText("Finishing the scan…");
        views->setCurrentWidget(empty);
    } else
        analysis(view);
}

void Window::activate(const QModelIndex &index) {
    if (!index.isValid() || !proxy.mapToSource(index).isValid()) return;
    auto row = listing.rows[proxy.mapToSource(index).row()];
    if (row.id < -1 && row.parent >= 0) {
        tabs->setCurrentIndex(Details);
        enter(row.id);
    } else if (row.id >= 0) {
        if (tabs->currentIndex() >= FileTypes) tabs->setCurrentIndex(Details);
        enter(row.id);
    } else if (row.parent >= 0) {
        if (tabs->currentIndex() == Details) {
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
    if (view == Suggestions || view == Ages) {
        chartBar->hide();
        showReview(view == Ages);
        return;
    }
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
    } else if (view == FileTypes) {
        QHash<QString, int> colors;
        for (auto obj : summary["types"].toArray()) {
            auto group = obj.toObject();
            Row r;
            r.name = group["name"].toString();
            r.allocated = group["allocated"].toInteger();
            r.size = group["size"].toInteger();
            r.files = group["count"].toInteger();
            r.share = root.allocated ? double(r.allocated) / root.allocated : 0;
            r.kind = fileGroup(r.name);
            if (!colors.contains(r.kind)) colors[r.kind] = int(colors.size());
            r.color = swatch(colors[r.kind]);
            rows.append(r);
        }
        qint64 groupBytes = 0;
        for (const auto &r : std::as_const(rows))
            groupBytes += r.allocated;
        for (auto &r : rows)
            r.share = groupBytes ? double(r.allocated) / groupBytes : 0;
        plot->types(rows, typeFilter);
        if (!typeFilter.isEmpty()) {
            rows.removeIf([this](const Row &r) { return r.kind != typeFilter; });
            detailToggle->setText("Show all types");
            detailToggle->show();
        }
        title = "By type   ·   Whole scan";
        displayList({{Name, "Extension", 0}, {Kind, "Type", 140}, onDisk, share, sizeCol, fileCol},
                    std::move(rows), 2, "No files found.");
        showStatus("Click a group or slice to filter the extensions below.");
    } else if (view == History) {
        title = countNoun(history.size(), "scan") + " of " + root.name;
        if (!deltas.isEmpty()) title += "   ·   " + countNoun(changes.size(), "change");
        plot->timeline(history);
        if (!deltas.isEmpty() && !showScans) {
            auto *line = static_cast<QHBoxLayout *>(changeSummary->layout());
            while (line->count() > 1) {
                auto *item = line->takeAt(0);
                delete item->widget();
                delete item;
            }
            auto chip = [&](const QString &text, QColor color) {
                auto *label = new QLabel;
                label->setTextFormat(Qt::PlainText);
                label->setText(text);
                QColor bg = color;
                bg.setAlpha(24);
                label->setStyleSheet("color:" + color.name() + ";background:" + bg.name(QColor::HexArgb) +
                                     ";border-radius:8px;padding:3px 8px;font-size:12px;");
                line->insertWidget(line->count() - 1, label);
            };
            const QColor gain = pref.dark ? "#ffae55" : "#ac5900", loss = pref.dark ? "#50d995" : "#10834d";
            const auto net = deltas.value(0);
            chip((net > 0 ? "+" : QString()) + pref.bytes(net, true), net > 0   ? gain
                                                                      : net < 0 ? loss
                                                                                : pref.muted());
            int grew = 0, shrank = 0, added = 0, removed = 0, renamed = 0;
            for (const auto &r : std::as_const(changes)) {
                if (r.note == "New folder")
                    ++added;
                else if (r.note == "No longer in scan")
                    ++removed;
                else if (r.note.startsWith("Renamed"))
                    ++renamed;
                else if (r.change.value_or(0) > 0)
                    ++grew;
                else
                    ++shrank;
            }
            if (grew) chip(countText(grew) + " grew", gain);
            if (shrank) chip(countText(shrank) + " shrank", loss);
            if (added) chip(countText(added) + " new", pref.accent());
            if (removed) chip(countText(removed) + " removed", pref.muted());
            if (renamed) chip(countText(renamed) + " renamed", pref.muted());
            changeSummary->show();
        }
        if (!changes.isEmpty()) {
            detailToggle->setText(showScans ? "Show Changes" : "Show Scans");
            detailToggle->show();
        }
        if (!changes.isEmpty() && !showScans) {
            displayList({{Name, "Folder", 0}, change, onDisk, {Note, "Status", 165}, where}, changes);
            showStatus("Compared with " + shortTime(baseTime) +
                       (baseRoot == rootPath ? "" : " in " + native(baseRoot)) +
                       "   ·   Largest changes first");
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
    }
    subTitle->setText(title);
}
