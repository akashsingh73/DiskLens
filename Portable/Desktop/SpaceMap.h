#pragma once
#include "Lens.h"

class SpaceMap final : public QWidget {
  public:
    explicit SpaceMap(const Outline &model);
    void display(int id, bool chart);
    std::function<void(int)> navigate;
    std::function<void(int, QPoint)> menu;
    std::function<void(QString)> hint;
    int tileCount() const { return int(tiles.size()); }
    int hit(QPointF point) const;

  protected:
    void paintEvent(QPaintEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    void mouseMoveEvent(QMouseEvent *) override;
    void mouseReleaseEvent(QMouseEvent *) override;
    void keyPressEvent(QKeyEvent *) override;
    void mouseDoubleClickEvent(QMouseEvent *) override;
    void contextMenuEvent(QContextMenuEvent *) override;
    void leaveEvent(QEvent *) override;

  private:
    struct Tile {
        int id, branch, depth;
        QRectF bounds;
        QPainterPath sector;
        int header = 0;
        bool leaf = true;
    };
    const Outline &tree;
    QList<Tile> tiles;
    int scope = 0, hovered = -1;
    bool chart = false;
    void layoutBranch(int id, int depth, int branch, QRectF rect);
    void paintMap(QPainter &);
    void paintChart(QPainter &);
};
