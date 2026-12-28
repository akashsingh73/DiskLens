#include "Lens.h"

Branch Outline::decode(const QJsonObject &o) {
    Branch b;
    b.name = o["name"].toString();
    b.key = o["key"].toString();
    b.parent = o["parent"].toInt(-1);
    b.files = o["files"].toInt();
    b.folders = o["folders"].toInt();
    b.directFiles = o["directFiles"].toInt();
    b.unreadable = o["unreadable"].toInt();
    b.allocated = o["allocated"].toInteger();
    b.size = o["size"].toInteger();
    b.directSize = o["directSize"].toInteger();
    b.directAllocated = o["directAllocated"].toInteger();
    b.modified = o["modified"].toInteger();
    b.hidden = o["hidden"].toBool();
    return b;
}
void Outline::replace(QList<Branch> data) {
    beginResetModel();
    nodes = std::move(data);
    for (int i = 1; i < nodes.size(); ++i)
        nodes[nodes[i].parent].children.append(i);
    arrange();
    endResetModel();
}
void Outline::refresh() {
    beginResetModel();
    arrange();
    endResetModel();
}
void Outline::arrange() {
    for (int id = 0; id < nodes.size(); ++id) {
        auto &n = nodes[id];
        n.visible.clear();
        for (int child : std::as_const(n.children)) {
            const auto &b = nodes[child];
            if ((pref.hidden || !b.hidden) && b.allocated >= pref.hideMB * 1000000LL) n.visible.append(child);
        }
        if (pref.loose && n.directFiles && n.directAllocated >= pref.hideMB * 1000000LL)
            n.visible.append(looseId(id));
        std::stable_sort(n.visible.begin(), n.visible.end(), [&](int a, int b) {
            if (!pref.byName && metric(a) != metric(b)) return metric(a) > metric(b);
            return QString::compare(name(a), name(b), Qt::CaseInsensitive) < 0;
        });
    }
}
QString Outline::path(int id) const {
    QStringList parts;
    for (int i = directory(id); i > 0; i = nodes[i].parent)
        parts.prepend(nodes[i].name);
    return parts.isEmpty() ? root : root + (root.endsWith('/') ? "" : "/") + parts.join('/');
}
qint64 Outline::metric(int id) const {
    const auto &n = nodes[directory(id)];
    if (pref.mode == Files) return id < 0 ? n.directFiles : n.files;
    if (pref.mode == Size) return id < 0 ? n.directSize : n.size;
    return id < 0 ? n.directAllocated : n.allocated;
}
double Outline::share(int id, bool parent) const {
    auto total = metric(parent && id ? parentId(id) : 0);
    return total > 0 ? double(metric(id)) / total : 0;
}
QString Outline::label(int id) const {
    if (pref.mode == Percent) return pref.percent(share(id, true));
    if (pref.mode == Files) return countText(metric(id));
    return pref.bytes(metric(id));
}
QList<int> Outline::parts(int id, qint64 &hidden) const {
    QList<int> result;
    hidden = 0;
    if (id < 0) return result;
    for (int child : nodes[id].children) {
        if (metric(child) <= 0) continue;
        if (pref.hidden || !nodes[child].hidden)
            result.append(child);
        else
            hidden += metric(child);
    }
    if (metric(looseId(id)) > 0) result.append(looseId(id));
    std::stable_sort(result.begin(), result.end(), [this](int a, int b) { return metric(a) > metric(b); });
    return result;
}
QModelIndex Outline::item(int i) const {
    if (i == -1 || directory(i) >= nodes.size()) return {};
    const int row = i ? nodes[parentId(i)].visible.indexOf(i) : 0;
    return row < 0 ? QModelIndex() : createIndex(row, 0, quintptr(i));
}
QModelIndex Outline::index(int row, int col, const QModelIndex &p) const {
    if (col || row < 0 || row >= rowCount(p)) return {};
    return createIndex(row, 0, quintptr(p.isValid() ? nodes[id(p)].visible[row] : 0));
}
QModelIndex Outline::parent(const QModelIndex &i) const {
    return i.isValid() ? item(parentId(id(i))) : QModelIndex();
}
int Outline::rowCount(const QModelIndex &p) const {
    if (!p.isValid()) return nodes.isEmpty() ? 0 : 1;
    return id(p) < 0 ? 0 : int(nodes[id(p)].visible.size());
}
QVariant Outline::data(const QModelIndex &i, int role) const {
    if (!i.isValid()) return {};
    int k = id(i);
    if (role == Qt::DisplayRole) return name(k);
    if (role == Qt::AccessibleTextRole) return name(k) + ", " + label(k);
    if (role == Qt::ToolTipRole) return native(path(k)).toHtmlEscaped() + "\n" + label(k);
    if (role == Qt::UserRole) return k;
    return {};
}

static void bar(QPainter &p, const QRectF &r, const Prefs &pref, double fraction) {
    p.setPen(Qt::NoPen);
    p.setBrush(pref.track());
    p.drawRoundedRect(r, 3, 3);
    if (fraction <= 0) return;
    auto filled = r;
    filled.setWidth(std::clamp(fraction * r.width(), 2., r.width()));
    QLinearGradient g(filled.topLeft(), filled.topRight());
    g.setColorAt(0, QColor("#74b9ff"));
    g.setColorAt(1, QColor("#3875f4"));
    p.setBrush(g);
    p.drawRoundedRect(filled, 3, 3);
}
void TreeRow::paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &ix) const {
    const int id = Outline::id(ix);
    const auto &pref = tree.pref;
    const auto &n = tree.nodes[directory(id)];
    auto r = o.rect.adjusted(2, 0, -9, 0);
    p->save();
    p->setRenderHint(QPainter::Antialiasing);
    if (o.state & QStyle::State_Selected) p->fillRect(o.rect, pref.dark ? "#304d72" : "#dbeaff");
    if (n.hidden) p->setOpacity(.62);
    auto text = tree.label(id);
    const int tw = qMax(67, o.fontMetrics.horizontalAdvance(text) + 3);
    p->setPen(pref.muted());
    p->drawText(r, Qt::AlignRight | Qt::AlignVCenter, text);
    r.adjust(0, 0, -tw - 8, 0);
    if (pref.bars && r.width() > 110) {
        double w = std::min(67., r.width() * .36);
        bar(*p, {r.right() - w, r.center().y() - 3., w, 6}, pref, tree.share(id, pref.parentScale));
        r.adjust(0, 0, -int(w) - 10, 0);
    }
    auto icon = id < 0               ? glyph(FileIcon, pref.muted())
                : n.unreadable && id ? glyph(AlertIcon, QColor("#e68b1c"))
                                     : glyph(FolderIcon);
    icon.paint(p, r.left(), r.center().y() - 8, 17, 17);
    r.setLeft(r.left() + 22);
    QFont f = o.font;
    f.setWeight(tree.share(id, false) * 100 >= pref.bold ? QFont::DemiBold : QFont::Normal);
    p->setFont(f);
    p->setPen(pref.text());
    p->drawText(r, Qt::AlignVCenter, p->fontMetrics().elidedText(tree.name(id), Qt::ElideMiddle, r.width()));
    p->restore();
}

Row Row::file(const QJsonObject &f) {
    Row r;
    r.path = f["path"].toString();
    r.name = r.path.section('/', -1);
    r.key = f["key"].toString();
    r.parent = f["parent"].toInt();
    r.hidden = f["hidden"].toBool();
    r.modified = f["modified"].toInteger();
    r.allocated = f["allocated"].toInteger();
    r.size = f["size"].toInteger();
    r.kind = r.name.lastIndexOf('.') > 0 ? fileGroup("." + r.name.section('.', -1)) : "File";
    return r;
}
void Listing::set(QList<Column> headers, QList<Row> items) {
    beginResetModel();
    columns = std::move(headers);
    rows = std::move(items);
    endResetModel();
}
void Listing::append(QList<Row> items) {
    if (items.isEmpty()) return;
    beginInsertRows({}, int(rows.size()), int(rows.size() + items.size() - 1));
    rows.append(std::move(items));
    endInsertRows();
}
QVariant Listing::headerData(int section, Qt::Orientation orientation, int role) const {
    if (orientation == Qt::Horizontal && role == Qt::DisplayRole) return columns[section].title;
    return {};
}
QVariant Listing::data(const QModelIndex &index, int role) const {
    if (!index.isValid()) return {};
    const auto &r = rows[index.row()];
    auto field = columns[index.column()].field;
    const bool raw = role == Qt::UserRole;
    if (role == Qt::DecorationRole && !index.column()) {
        if (r.color.isValid()) {
            QPixmap dot(12, 12);
            dot.fill(Qt::transparent);
            QPainter p(&dot);
            p.setRenderHint(QPainter::Antialiasing);
            p.setBrush(r.color);
            p.setPen(Qt::NoPen);
            p.drawRoundedRect(QRectF(1, 1, 10, 10), 3, 3);
            return dot;
        }
        return glyph(r.id >= 0 ? FolderIcon : FileIcon, pref.muted());
    }
    if (role == Qt::TextAlignmentRole)
        return int((field == Name || field == Location || field == Kind || field == Note ? Qt::AlignLeft
                                                                                         : Qt::AlignRight) |
                   Qt::AlignVCenter);
    if (role == Qt::ForegroundRole) {
        if (field == Change && r.change && *r.change) return QColor(*r.change > 0 ? "#e28323" : "#20a36d");
        if (r.hidden || field == Location || field == Kind || field == Note) return pref.muted();
    }
    if (role == Qt::ToolTipRole) return (field == Note ? r.note : native(r.path)).toHtmlEscaped();
    if (!raw && role != Qt::DisplayRole) return {};
    switch (field) {
    case Name:
        return r.name;
    case Allocated:
        if (raw) return r.allocated;
        return pref.bytes(r.allocated);
    case Logical:
        if (raw) return r.size;
        return pref.bytes(r.size);
    case FileCount:
        if (raw) return r.files;
        return countText(r.files);
    case FolderCount:
        if (raw) return r.folders;
        return countText(r.folders);
    case Modified:
        if (raw) return r.modified;
        return shortTime(r.modified);
    case Share:
        if (raw) return r.share;
        return pref.percent(r.share);
    case Location:
        return native(r.path);
    case Kind:
        return r.kind;
    case Note:
        return r.note;
    case Change:
        if (!r.change) return {};
        if (raw) return *r.change;
        return (*r.change > 0 ? "+" : "") + pref.bytes(*r.change);
    }
    return {};
}
void SizeBar::paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &i) const {
    QStyledItemDelegate::paint(p, o, i);
    const int width = o.rect.width() - qMax(73, o.fontMetrics.horizontalAdvance(i.data().toString()) + 20);
    if (width < 12 || !pref.bars) return;
    p->save();
    p->setRenderHint(QPainter::Antialiasing);
    bar(*p, {o.rect.left() + 7., o.rect.center().y() - 3., double(width), 6}, pref,
        i.data(Qt::UserRole).toDouble());
    p->restore();
}
