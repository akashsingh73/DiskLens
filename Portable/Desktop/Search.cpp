#include "Window.h"
#include "../SearchTerms.hpp"

namespace {
class SearchRow final : public QStyledItemDelegate {
    const Prefs &pref;
    const QList<Row> &rows;
    QLineEdit *field;

  public:
    SearchRow(const Prefs &p, const QList<Row> &results, QLineEdit *input, QObject *parent)
        : QStyledItemDelegate(parent), pref(p), rows(results), field(input) {}
    QSize sizeHint(const QStyleOptionViewItem &, const QModelIndex &) const override { return {120, 48}; }
    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        if (index.row() < 0 || index.row() >= rows.size()) return;
        const auto &r = rows[index.row()];
        const auto rect = o.rect.adjusted(5, 1, -5, -1);
        p->save();
        p->setRenderHint(QPainter::Antialiasing);
        p->setPen(Qt::NoPen);
        if (o.state & (QStyle::State_Selected | QStyle::State_MouseOver)) {
            QColor tint = pref.accent();
            tint.setAlpha((o.state & QStyle::State_Selected) ? 42 : 18);
            p->setBrush(tint);
            p->drawRoundedRect(rect, 7, 7);
        }
        glyph(r.id >= 0 ? FolderIcon : FileIcon, pref.muted())
            .paint(p, rect.left() + 9, rect.top() + 11, 24, 24);
        const auto amount = pref.bytes(pref.mode == Size ? r.size : r.allocated);
        const auto w = qMax(o.fontMetrics.horizontalAdvance(amount) + 16, 90);
        const auto space = rect.adjusted(42, 4, -w - 10, -3);
        auto title = o.fontMetrics.elidedText(r.name, Qt::ElideMiddle, space.width() - 16);
        QTextLayout name(title, o.font);
        QList<QTextLayout::FormatRange> marks;
        for (const auto &word : field->text().simplified().split(' ', Qt::SkipEmptyParts)) {
            QTextCharFormat weight;
            weight.setFontWeight(QFont::Bold);
            for (int at = title.indexOf(word, 0, Qt::CaseInsensitive); at >= 0;
                 at = title.indexOf(word, at + word.size(), Qt::CaseInsensitive))
                marks.append({at, int(word.size()), weight});
        }
        name.setFormats(marks);
        name.beginLayout();
        auto line = name.createLine();
        if (line.isValid()) line.setLineWidth(space.width());
        name.endLayout();
        p->setPen(pref.text());
        name.draw(p, space.topLeft());
        p->drawText(rect.adjusted(0, 5, -10, 0), Qt::AlignTop | Qt::AlignRight, amount);
        QFont small = o.font;
        small.setPixelSize(11);
        p->setFont(small);
        p->setPen(pref.muted());
        p->drawText(space, Qt::AlignLeft | Qt::AlignBottom,
                    p->fontMetrics().elidedText(native(QFileInfo(r.path).absolutePath()) +
                                                    (r.note.isEmpty() ? "" : " · " + r.note),
                                                Qt::ElideMiddle, space.width()));
        QRectF bar(rect.right() - 66, rect.bottom() - 14, 56, 4);
        p->setPen(Qt::NoPen);
        p->setBrush(pref.track());
        p->drawRoundedRect(bar, 2, 2);
        bar.setWidth(qBound(0., 56 * r.share, 56.));
        p->setBrush(pref.accent());
        p->drawRoundedRect(bar, 2, 2);
        p->restore();
    }
};
} // namespace

void Window::setupSearch() {
    searchPanel = new QFrame(this);
    searchPanel->setObjectName("searchPanel");
    searchPanel->hide();
    auto *shadow = new QGraphicsDropShadowEffect(searchPanel);
    shadow->setOffset(0, 6);
    shadow->setBlurRadius(26);
    shadow->setColor(QColor(0, 0, 0, 55));
    searchPanel->setGraphicsEffect(shadow);
    auto *layout = new QVBoxLayout(searchPanel);
    layout->setContentsMargins(7, 7, 7, 8);
    auto *top = new QHBoxLayout;
    search = new QLineEdit;
    search->setObjectName("search");
    search->addAction(glyph(SearchIcon), QLineEdit::LeadingPosition);
    search->setPlaceholderText("Search files and folders");
    search->setClearButtonEnabled(true);
    search->setMinimumHeight(34);
    top->addWidget(search, 1);
    auto *dismiss = new QPushButton("Esc");
    dismiss->setAccessibleName("Close search");
    top->addWidget(dismiss);
    layout->addLayout(top);
    hits = new QListWidget;
    hits->setObjectName("hits");
    hits->setAccessibleName("Search results");
    hits->setMouseTracking(true);
    hits->setUniformItemSizes(true);
    hits->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    hits->setItemDelegate(new SearchRow(pref, matches, search, hits));
    hits->setContextMenuPolicy(Qt::CustomContextMenu);
    searchHelp = new QLabel;
    searchHelp->setAlignment(Qt::AlignCenter);
    searchHelp->setWordWrap(true);
    searchHelp->setMargin(60);
    searchHelp->setObjectName("muted");
    searchStatus = new QLabel;
    searchStatus->setObjectName("searchStatus");
    searchStatus->setMargin(4);
    layout->addWidget(hits, 1);
    layout->addWidget(searchHelp, 1);
    layout->addWidget(searchStatus);
    connect(dismiss, &QPushButton::clicked, this, &Window::closeSearch);
    connect(searchButton, &QPushButton::clicked, this, &Window::openSearch);
    connect(hits, &QListWidget::itemClicked, this,
            [this](QListWidgetItem *item) { chooseMatch(hits->row(item)); });
    connect(hits, &QWidget::customContextMenuRequested, this, [this](QPoint pt) {
        int i = hits->indexAt(pt).row();
        if (i < 0 || i >= matches.size()) return;
        Row r = matches[i];
        const int generation = searchToken;
        QMenu menu(this);
        menu.addAction("Show in DiskLens", this, [this, generation, r] {
            if (generation != searchToken) return;
            for (int j = 0; j < matches.size(); ++j)
                if (matches[j].path == r.path) {
                    chooseMatch(j);
                    break;
                }
        });
        menu.addAction("Reveal in File Manager", this, [this, r] { reveal(r); });
        menu.addAction("Copy Path", this, [r] { QApplication::clipboard()->setText(native(r.path)); });
        menu.exec(hits->viewport()->mapToGlobal(pt));
    });
    searchTimer.setInterval(90);
    searchTimer.setSingleShot(true);
    connect(&searchTimer, &QTimer::timeout, this, &Window::runSearch);
    connect(search, &QLineEdit::textChanged, this, [this] {
        --searchToken;
        searchTimer.stop();
        matches.clear();
        hits->clear();
        if (!searchPanel->isVisible()) return;
        if (search->text().trimmed().isEmpty())
            runSearch();
        else
            searchTimer.start();
    });
}

void Window::placeSearch() {
    int right = searchButton->mapTo(this, QPoint(searchButton->width(), searchButton->height())).x();
    int y = searchButton->mapTo(this, QPoint(0, searchButton->height())).y() + 5;
    int w = qMin(620, width() - 32);
    searchPanel->setGeometry(qMax(16, right - w), y, w, qMin(470, height() - y - 16));
}
void Window::openSearch() {
    if (scanning || !searchButton->isEnabled() || model.nodes.isEmpty()) return;
    placeSearch();
    searchPanel->show();
    searchPanel->raise();
    search->setFocus();
    search->selectAll();
    runSearch();
}
void Window::closeSearch() {
    --searchToken;
    searchTimer.stop();
    searchPanel->hide();
    hits->clear();
    matches.clear();
    searching = false;
}
void Window::chooseMatch(int index) {
    if (index < 0 || index >= matches.size()) return;
    const auto r = matches[index];
    closeSearch();
    if (r.id >= 0) {
        if (tabs->currentIndex() >= FileTypes) tabs->setCurrentIndex(Details);
        enter(r.id);
        tree->setFocus();
    } else if (r.parent >= 0) {
        tabs->setCurrentIndex(Details);
        filesFor = -1;
        selectPath = r.path;
        enter(r.parent);
        table->setFocus();
    }
}

void Window::runSearch() {
    if (!searchPanel->isVisible() || model.nodes.isEmpty() || scanning) return;
    const auto generation = --searchToken;
    searchTimer.stop();
    hits->clear();
    matches.clear();
    SearchTerms terms(search->text());
    if (terms.isEmpty()) {
        hits->hide();
        searchHelp->setText("<b>Find folders and files by name</b><br><br>Type part of a name or several "
                            "words in any order. Case and accents don’t matter. Folders and Top Files appear "
                            "first, then other files as DiskLens reads each folder.");
        searchHelp->show();
        searchStatus->setText("Search this scan");
        return;
    }
    folderHits = fileHits = searchOffset = 0;
    searching = true;
    for (auto obj : summary["topFiles"].toArray()) {
        auto r = Row::file(obj.toObject());
        if ((pref.hidden || !r.hidden) && terms.matches(r.name)) matches.append(r);
    }
    searchFolders(1, generation);
}
void Window::searchFolders(int start, int generation) {
    if (searchToken != generation) return;
    SearchTerms terms(search->text());
    int until = qMin(int(model.nodes.size()), start + 4096);
    for (int i = start; i < until; ++i) {
        const auto &n = model.nodes[i];
        if ((pref.hidden || !n.hidden) && terms.matches(n.name)) {
            ++folderHits;
            matches.append(folderRow(i));
        }
    }
    if (until < model.nodes.size()) {
        if (matches.size() > 1000 || start == 1) showMatches();
        QTimer::singleShot(0, this, [this, until, generation] { searchFolders(until, generation); });
        return;
    }
    showMatches();
    QTimer::singleShot(180, this, [this, generation] {
        if (generation == searchToken) request("matches");
    });
}
void Window::showMatches() {
    QString selected = hits->currentIndex().data(Qt::UserRole).toString();
    auto measure = [this](const Row &r) { return pref.mode == Size ? r.size : r.allocated; };
    std::stable_sort(matches.begin(), matches.end(), [&](const Row &a, const Row &b) {
        if (measure(a) != measure(b)) return measure(a) > measure(b);
        return a.path < b.path;
    });
    QSet<QString> seen;
    QList<Row> result;
    const auto &root = model.nodes.first();
    const auto total = qMax<qint64>(1, pref.mode == Size ? root.size : root.allocated);
    for (auto &row : matches) {
        if (seen.contains(row.path)) continue;
        seen.insert(row.path);
        row.share = double(measure(row)) / total;
        result.append(row);
        if (result.size() == 500) break;
    }
    matches = std::move(result);
    auto scroll = hits->verticalScrollBar()->value();
    hits->setUpdatesEnabled(false);
    hits->clear();
    int current = 0;
    for (int i = 0; i < matches.size(); ++i) {
        const auto &row = matches[i];
        auto *item = new QListWidgetItem(row.name, hits);
        item->setData(Qt::UserRole, row.path);
        item->setToolTip(native(row.path).toHtmlEscaped());
        if (row.path == selected) current = i;
    }
    if (!matches.isEmpty()) hits->setCurrentRow(current);
    hits->verticalScrollBar()->setValue(scroll);
    hits->setUpdatesEnabled(true);
    hits->setVisible(!matches.isEmpty());
    searchHelp->setVisible(matches.isEmpty());
    searchHelp->setText(searching ? "Looking for files…" : "No matching files or folders");
    int visibleFiles =
        int(std::count_if(matches.cbegin(), matches.cend(), [](const Row &r) { return r.id < 0; }));
    auto text = countNoun(folderHits, "folder") + "   ·   " + countNoun(qMax(visibleFiles, fileHits), "file");
    if (fileHits + folderHits > 500) text += "   ·   Showing the largest 500";
    text += searching ? QString("   ·   Reading folders… %1 %").arg(100LL * searchOffset / model.nodes.size())
                      : "   ·   ↑ ↓ to select     Enter to open";
    searchStatus->setText(text);
}
