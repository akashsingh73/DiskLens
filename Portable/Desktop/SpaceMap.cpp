#include "SpaceMap.h"

// Same squarified layout as DiskLens/TreemapView.swift. Add to the current
// strip until doing so would worsen the aspect ratio of its thinnest tile.
static QList<QRectF> squarify(QList<double> areas, QRectF rect) {
    QList<QRectF> result(areas.size());
    double sum = 0;
    for (auto x : areas)
        sum += x;
    if (!sum) return result;
    for (double &x : areas)
        x *= rect.width() * rect.height() / sum;
    int start = 0;
    while (start < areas.size()) {
        const auto side = qMin(rect.width(), rect.height());
        if (side <= 0) break;
        auto worst = [side](double total, double low, double high) {
            double ratio = total * total / (side * side);
            return qMax(high / ratio, ratio / low);
        };
        double total = areas[start], low = total, high = total;
        int end = start + 1;
        while (end < areas.size()) {
            double x = areas[end];
            if (worst(total + x, qMin(low, x), qMax(high, x)) > worst(total, low, high)) break;
            low = qMin(low, x);
            high = qMax(high, x);
            total += x;
            ++end;
        }
        const bool vertical = rect.width() >= rect.height();
        const double span = total / side;
        double pos = vertical ? rect.top() : rect.left();
        for (int i = start; i < end; ++i) {
            const double length = areas[i] / span;
            result[i] =
                vertical ? QRectF(rect.left(), pos, span, length) : QRectF(pos, rect.top(), length, span);
            pos += length;
        }
        if (vertical)
            rect.setLeft(rect.left() + span);
        else
            rect.setTop(rect.top() + span);
        start = end;
    }
    return result;
}

SpaceMap::SpaceMap(const Outline &model) : tree(model) {
    setMouseTracking(true);
    setFocusPolicy(Qt::StrongFocus);
    setObjectName("spaceMap");
    setMinimumSize(320, 260);
}
void SpaceMap::display(int id, bool isChart) {
    scope = id;
    chart = isChart;
    setAccessibleName(chart ? "Folder size chart" : "Treemap");
    tiles.clear();
    hovered = -1;
    setToolTip({});
    unsetCursor();
    update();
}
void SpaceMap::resizeEvent(QResizeEvent *) {
    tiles.clear();
    hovered = -1;
}

void SpaceMap::layoutBranch(int id, int depth, int branch, QRectF rect) {
    const auto index = tiles.size();
    tiles.append({id, branch, depth, rect, {}});
    const auto &pref = tree.pref;
    if (depth >= pref.depth || id < 0) return;
    qint64 hidden = 0;
    auto items = tree.parts(id, hidden);
    if (items.isEmpty()) return;
    // A leaf with only loose files is more useful under its own folder name.
    if (depth > 0 && items.size() == 1 && items.first() < 0 && hidden == 0) return;
    const int pad = depth < 3 ? 2 : 1;
    auto inner = rect.adjusted(pad, pad, -pad, -pad);
    if (depth == 1 && rect.width() >= 70 && rect.height() >= 48) {
        tiles[index].header = 19;
        inner.setTop(rect.top() + 19);
    }
    if (qMin(inner.width(), inner.height()) <= pref.minTile) return;
    QList<double> areas;
    for (int child : items)
        areas.append(double(tree.metric(child)));
    if (hidden) areas.append(double(hidden));
    const auto rects = squarify(areas, inner);
    for (int i = 0; i < items.size(); ++i) {
        if (qMin(rects[i].width(), rects[i].height()) < pref.minTile) continue;
        tiles[index].leaf = false;
        layoutBranch(items[i], depth + 1, depth ? branch : i, rects[i]);
    }
}

void SpaceMap::paintMap(QPainter &p) {
    if (tiles.isEmpty()) layoutBranch(scope, 0, -1, rect());
    const auto &pref = tree.pref;
    for (int index = 0; index < tiles.size(); ++index) {
        const auto &t = tiles.at(index);
        if (index == 0 && !t.leaf) continue;
        QRectF r = t.bounds.adjusted(.7, .7, -.7, -.7);
        QColor base = swatch(pref.byDepth ? qMax(0, t.depth - 1) : t.branch);
        double factor = qMax(0, t.depth - 1) / double(qMax(1, pref.depth - 1));
        double sat = base.hsvSaturationF() * (1 - .45 * factor);
        double val = base.valueF() + (1 - base.valueF()) * .7 * factor;
        if (t.id < 0 && t.depth > 1) {
            sat *= .53;
            val *= .96;
        }
        auto col = QColor::fromHsvF(base.hsvHueF(), sat, val);
        if (pref.dark) col = col.darker(122);
        p.setPen(QPen(QColor(255, 255, 255, pref.dark ? 110 : 205), 1));
        if (pref.cushion && t.leaf) {
            QLinearGradient g(r.topLeft(), r.bottomLeft());
            g.setColorAt(0, col.lighter(114));
            g.setColorAt(1, col.darker(110));
            p.setBrush(g);
        } else
            p.setBrush(col);
        const double radius = qMin(4., qMin(r.width(), r.height()) * .15);
        p.drawRoundedRect(r, radius, radius);
        if ((!t.leaf && !t.header) || r.width() < 48 || r.height() < 17) continue;
        QFont f = font();
        f.setPixelSize(t.depth <= 1 ? 12 : 11);
        f.setWeight(QFont::DemiBold);
        p.setFont(f);
        const int w = int(r.width()) - 10;
        auto label = p.fontMetrics().elidedText(tree.name(t.id), Qt::ElideMiddle, w);
        if (t.id < 0 && label != tree.name(t.id)) continue;
        auto number = tree.label(t.id);
        const bool light = .21 * col.redF() + .72 * col.greenF() + .07 * col.blueF() > .64;
        auto ink = light ? QColor("#283144") : QColor(Qt::white);
        auto draw = [&](int x, int y, const QString &s) {
            if (!light) {
                p.setPen(QColor(0, 0, 0, 65));
                p.drawText(x, y + 1, s);
            }
            p.setPen(ink);
            p.drawText(x, y, s);
        };
        int x = int(r.left()) + 5, y = int(r.top()) + 14;
        draw(x, y, label);
        const int offset = p.fontMetrics().horizontalAdvance(label) + 6;
        f.setWeight(QFont::Normal);
        f.setPixelSize(11);
        p.setFont(f);
        if (t.header) {
            if (offset + p.fontMetrics().horizontalAdvance(number) <= w) draw(x + offset, y, number);
        } else if (r.height() > 34 && p.fontMetrics().horizontalAdvance(number) <= w)
            draw(x, y + 14, number);
    }
    if (hovered >= 0 && hovered < tiles.size()) {
        p.setPen(QPen(Qt::white, 2));
        p.setBrush(QColor(255, 255, 255, 44));
        p.drawRoundedRect(tiles[hovered].bounds.adjusted(1, 1, -1, -1), 4, 4);
    }
}

void SpaceMap::paintChart(QPainter &p) {
    tiles.clear();
    qint64 hidden;
    auto ids = tree.parts(scope, hidden);
    const auto &pref = tree.pref;
    qint64 total = hidden;
    for (int id : ids)
        total += tree.metric(id);
    if (ids.isEmpty() || !total) {
        p.setPen(pref.muted());
        p.drawText(rect(), Qt::AlignCenter, "No items to chart");
        return;
    }
    const int n = qMin(int(ids.size()), 12);
    qint64 remainder = hidden;
    for (int i = n; i < ids.size(); ++i)
        remainder += tree.metric(ids[i]);
    int other = int(ids.size()) - n;
    ids.resize(n);
    if (remainder) ids.append(-1);
    const int size = qMin(qMin(width() * 2 / 5, height() - 48), 300);
    const QRectF outer(16, 10, size, size);
    const QRectF inner = outer.adjusted(size * .19, size * .19, -size * .19, -size * .19);
    int left = pref.pie ? size + 44 : 16;
    int rowHeight = qMin(pref.pie ? 26 : 30, (height() - 18) / int(ids.size()));
    QSet<QString> labels;
    double angle = 90;
    for (int i = 0; i < ids.size(); ++i) {
        int id = ids[i];
        auto value = id == -1 ? remainder : tree.metric(id);
        double ratio = double(value) / total;
        QColor color = id < -1 ? QColor("#b7bbc2") : swatch(id == -1 ? -1 : i);
        if (i == hovered) color = color.lighter(114);
        QPainterPath sector;
        if (pref.pie) {
            // Inset the two arcs independently, keeping the gap the same
            // width at both radii. Very small sectors still get a thin slice.
            const double sweep = 360 * ratio;
            const double radius = qMin(3., ratio * size * .25);
            const double gap = ids.size() == 1 ? 0. : radius + 1.2;
            const double a = qMin(.44 * sweep, qRadiansToDegrees(2 * gap / outer.width()));
            const double b = qMin(.44 * sweep, qRadiansToDegrees(2 * gap / inner.width()));
            auto outside = outer.adjusted(radius, radius, -radius, -radius);
            auto inside = inner.adjusted(-radius, -radius, radius, radius);
            sector.arcMoveTo(outside, angle - a);
            sector.arcTo(outside, angle - a, 2 * a - sweep);
            angle -= sweep;
            sector.arcTo(inside, angle + b, sweep - 2 * b);
            sector.closeSubpath();
            p.setPen(QPen(color, 2 * radius, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
            p.setBrush(color);
            p.drawPath(sector);
        }
        int y = 9 + i * rowHeight;
        QRectF row(left, y, qMin(pref.pie ? 410 : width(), width() - left - 24), rowHeight);
        if (i == hovered && id != -1) {
            p.setPen(Qt::NoPen);
            p.setBrush(QColor(pref.dark ? "#323e50" : "#edf4ff"));
            p.drawRoundedRect(row, 6, 6);
        }
        tiles.append({id, i, 1, row, sector});
        p.setPen(Qt::NoPen);
        p.setBrush(color);
        p.drawRoundedRect(QRectF(left + 4, y + rowHeight / 2 - 5, 10, 10), 3, 3);
        const int space = pref.pie ? qMax(0, int(row.width()) - 165) : int(row.width()) / 3;
        QString name = id < -1    ? "Files in this folder"
                       : id == -1 ? (other ? QString("Other (%1 more)").arg(other) : "Hidden")
                                  : tree.name(id);
        const auto base = name;
        for (int j = 2; labels.contains(name); ++j)
            name = base + QString(" (%1)").arg(j);
        labels.insert(name);
        p.setPen(pref.text());
        p.drawText(row.adjusted(24, 0, 0, 0), Qt::AlignVCenter,
                   p.fontMetrics().elidedText(name, Qt::ElideMiddle, space));
        QString number = id != -1             ? tree.label(id)
                         : pref.mode == Files ? countNoun(value, "file")
                                              : pref.bytes(value);
        p.drawText(row.adjusted(0, 0, -54, 0), Qt::AlignVCenter | Qt::AlignRight, number);
        p.setPen(pref.muted());
        p.drawText(row.adjusted(0, 0, -5, 0), Qt::AlignVCenter | Qt::AlignRight,
                   QLocale().toString(100 * ratio, 'f', 0) + " %");
        if (!pref.pie) {
            int available = qMax(1, int(row.width()) - space - 212);
            QRectF r(left + space + 35, row.center().y() - 5, available, 10);
            p.setPen(Qt::NoPen);
            p.setBrush(pref.track());
            p.drawRoundedRect(r, 3, 3);
            r.setWidth(available * double(value) / qMax<qint64>(1, tree.metric(ids.first())));
            r.setWidth(qMin(double(available), r.width()));
            p.setBrush(color);
            p.drawRoundedRect(r, 3, 3);
        }
    }
    if (pref.pie) {
        p.setPen(pref.muted());
        p.drawText(inner.translated(0, 12), Qt::AlignCenter, countNoun(ids.size(), "item"));
        QFont bold = font();
        bold.setBold(true);
        bold.setPixelSize(17);
        p.setFont(bold);
        p.setPen(pref.text());
        p.drawText(inner.translated(0, -9), Qt::AlignCenter, tree.label(scope));
    }
}
void SpaceMap::paintEvent(QPaintEvent *) {
    if (scope < 0 || scope >= tree.nodes.size()) return;
    QPainter p(this);
    p.setRenderHint(QPainter::Antialiasing);
    if (chart)
        paintChart(p);
    else if (!tree.metric(scope)) {
        p.setPen(tree.pref.muted());
        p.drawText(rect(), Qt::AlignCenter, "No space to display");
    } else
        paintMap(p);
}
int SpaceMap::hit(QPointF pos) const {
    for (int i = int(tiles.size()) - 1; i >= 0; --i)
        if (tiles[i].bounds.contains(pos) || tiles[i].sector.contains(pos)) return i;
    return -1;
}
void SpaceMap::mouseMoveEvent(QMouseEvent *e) {
    int i = hit(e->position());
    if (i == hovered) return;
    hovered = i;
    int id = i < 0 ? -1 : tiles[i].id;
    QString text = id == -1 ? QString() : native(tree.path(id)) + "   ·   " + tree.label(id);
    setToolTip(text.toHtmlEscaped());
    setCursor(id == -1 ? Qt::ArrowCursor : Qt::PointingHandCursor);
    if (hint) hint(text);
    update();
}
void SpaceMap::mouseReleaseEvent(QMouseEvent *e) {
    auto i = hit(e->position());
    if (chart && e->button() == Qt::LeftButton && i >= 0 && tiles[i].id != -1 && navigate)
        navigate(tiles[i].id);
    else if (!chart && i >= 0) {
        hovered = i;
        update();
    }
}
void SpaceMap::keyPressEvent(QKeyEvent *e) {
    if (tiles.isEmpty()) return;
    if (e->key() == Qt::Key_Return || e->key() == Qt::Key_Enter) {
        if (hovered >= 0 && hovered < tiles.size() && tiles[hovered].id != -1 && navigate)
            navigate(tiles[hovered].id);
        return;
    }
    int dir = e->key() == Qt::Key_Right || e->key() == Qt::Key_Down ? 1
              : e->key() == Qt::Key_Up || e->key() == Qt::Key_Left  ? -1
                                                                    : 0;
    if (!dir) {
        QWidget::keyPressEvent(e);
        return;
    }
    for (int count = 0; count < tiles.size(); ++count) {
        hovered = (hovered + dir + int(tiles.size())) % int(tiles.size());
        if (tiles[hovered].id != -1 && tiles[hovered].id != scope) break;
    }
    auto id = tiles[hovered].id;
    if (id != -1 && hint) hint(native(tree.path(id)) + "   ·   " + tree.label(id));
    update();
}
void SpaceMap::mouseDoubleClickEvent(QMouseEvent *e) {
    if (chart) return;
    int i = hit(e->position());
    if (e->button() == Qt::LeftButton && i >= 0 && tiles[i].id != -1 && navigate) navigate(tiles[i].id);
}
void SpaceMap::contextMenuEvent(QContextMenuEvent *e) {
    int i = hit(e->pos());
    if (i >= 0 && menu && tiles[i].id != -1) menu(tiles[i].id, e->globalPos());
}
void SpaceMap::leaveEvent(QEvent *) {
    hovered = -1;
    if (hint) hint({});
    update();
}
