#pragma once
#include "Lens.h"

class AnalysisPlot final : public QWidget {
    const Prefs &pref;
    QList<Row> groups;
    QJsonArray points;
    QString filter;
    QList<QPair<QPainterPath, QString>> targets;

  public:
    explicit AnalysisPlot(const Prefs &p) : pref(p) {
        setMouseTracking(true);
        setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
    }
    std::function<void(QString)> select;
    void types(const QList<Row> &extensions, const QString &selected) {
        groups.clear();
        points = {};
        filter = selected;
        for (const auto &r : extensions) {
            auto it =
                std::find_if(groups.begin(), groups.end(), [&](const Row &g) { return g.name == r.kind; });
            if (it == groups.end()) {
                Row row;
                row.name = r.kind;
                row.color = r.color;
                groups.append(row);
                it = groups.end() - 1;
            }
            it->allocated += r.allocated;
            it->files += r.files;
        }
        std::stable_sort(groups.begin(), groups.end(),
                         [](const Row &a, const Row &b) { return a.allocated > b.allocated; });
        setAccessibleName("File types by space on disk");
        setFixedHeight(qMax(198, 24 * int(groups.size()) + 18));
        setVisible(!groups.isEmpty());
        update();
    }
    void timeline(const QJsonArray &history) {
        groups.clear();
        points = history;
        setAccessibleName("Space on disk over time");
        setFixedHeight(history.size() < 2 ? 72 : 152);
        show();
        update();
    }

  private:
    void paintEvent(QPaintEvent *) override {
        targets.clear();
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        if (points.size() < 2 && groups.isEmpty()) {
            p.setPen(pref.muted());
            p.drawText(rect(), Qt::AlignCenter,
                       points.isEmpty() ? "Complete a scan to start tracking space over time."
                                        : "Scan this folder again to compare space over time.");
        } else if (!points.isEmpty())
            drawTrend(p);
        else if (!groups.isEmpty())
            drawTypes(p);
    }
    void drawTrend(QPainter &p) {
        qint64 peak = 1;
        for (auto h : points)
            peak = qMax(peak, h.toObject()["allocated"].toInteger());
        const QRectF plot = QRectF(rect()).adjusted(110, 8, -24, -32);
        p.setPen(pref.muted());
        for (int i = 0; i <= 2; i++) {
            auto y = plot.bottom() - plot.height() * i / 2;
            p.setPen(pref.track());
            p.drawLine(QPointF(plot.left(), y), QPointF(plot.right(), y));
            p.setPen(pref.muted());
            p.drawText(QRectF(0, y - 9, 99, 18), Qt::AlignRight | Qt::AlignVCenter,
                       pref.bytes(peak / 2 * i, true));
        }
        QPolygonF data;
        for (int i = 0; i < points.size(); ++i) {
            double x =
                points.size() == 1 ? plot.center().x() : plot.left() + i * plot.width() / (points.size() - 1);
            auto rec = points[i].toObject();
            double y = plot.bottom() - plot.height() * (double(rec["allocated"].toInteger()) / peak);
            data.append(QPointF(x, y));
            if (i == 0 || i == points.size() - 1) {
                auto label = shortTime(rec["time"].toInteger());
                p.drawText(QRectF(plot.left(), plot.bottom() + 8, plot.width(), 20),
                           (points.size() == 1 ? Qt::AlignHCenter
                            : i                ? Qt::AlignRight
                                               : Qt::AlignLeft) |
                               Qt::AlignVCenter,
                           label);
            }
        }
        p.setPen(QPen(pref.accent(), 2));
        p.drawPolyline(data);
        p.setBrush(pref.accent());
        for (auto point : data)
            p.drawEllipse(point, 3, 3);
    }
    void drawTypes(QPainter &p) {
        qint64 total = 0, focus = 0;
        for (const auto &g : groups) {
            total += g.allocated;
            if (g.name == filter) focus = g.allocated;
        }
        const QRectF circle(18, (height() - 174) / 2., 174, 174);
        const auto inner = circle.adjusted(29, 29, -29, -29);
        double angle = 90;
        int y = (height() - groups.size() * 24) / 2;
        for (const auto &g : groups) {
            double share = total ? double(g.allocated) / total : 0;
            bool selected = filter.isEmpty() || filter == g.name;
            p.setOpacity(selected ? 1 : .45);
            QPainterPath path;
            path.arcMoveTo(circle, angle);
            path.arcTo(circle, angle, -360 * share);
            angle -= 360 * share;
            path.arcTo(inner, angle, 360 * share);
            path.closeSubpath();
            p.setPen(QPen(QColor(pref.dark ? "#212226" : "#ffffff"), 2));
            p.setBrush(g.color);
            p.drawPath(path);
            QRectF r(216, y, width() - 240, 24);
            path.addRect(r);
            targets.append({path, g.name});
            p.setPen(Qt::NoPen);
            p.drawRoundedRect(QRectF(222, y + 7, 10, 10), 3, 3);
            p.setPen(pref.text());
            p.drawText(r.adjusted(26, 0, 0, 0), Qt::AlignVCenter, g.name);
            if (width() > 665)
                p.drawText(r.adjusted(0, 0, -192, 0), Qt::AlignVCenter | Qt::AlignRight,
                           countText(g.files) + (g.files == 1 ? " file" : " files"));
            p.drawText(r.adjusted(0, 0, -72, 0), Qt::AlignVCenter | Qt::AlignRight, pref.bytes(g.allocated));
            p.setPen(pref.muted());
            p.drawText(r, Qt::AlignRight | Qt::AlignVCenter, pref.percent(share));
            y += 24;
        }
        p.setOpacity(1);
        p.setPen(pref.muted());
        p.drawText(inner.translated(0, 11), Qt::AlignCenter, filter.isEmpty() ? "All files" : filter);
        QFont f = font();
        f.setWeight(QFont::DemiBold);
        f.setPixelSize(15);
        p.setFont(f);
        p.setPen(pref.text());
        p.drawText(inner.translated(0, -8), Qt::AlignCenter,
                   pref.bytes(filter.isEmpty() ? total : focus, true));
    }
    void mouseMoveEvent(QMouseEvent *e) override {
        for (const auto &item : std::as_const(targets))
            if (item.first.contains(e->position())) {
                setCursor(Qt::PointingHandCursor);
                return;
            }
        unsetCursor();
    }
    void mouseReleaseEvent(QMouseEvent *e) override {
        if (e->button() != Qt::LeftButton || !select) return;
        for (auto item : std::as_const(targets))
            if (item.first.contains(e->position())) {
                select(item.second == filter ? QString() : item.second);
                return;
            }
    }
};
