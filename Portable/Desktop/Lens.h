#pragma once
#include <QtWidgets>
#include <algorithm>
#include <cmath>
#include <functional>
#include <optional>

enum View { Details, Treemap, Chart, FileTypes, TopFiles, Ages, History, Suggestions };
enum Measure { OnDisk, Size, Files, Percent };
enum Glyph {
    DetailIcon,
    MapIcon,
    ChartIcon,
    TypeIcon,
    TopIcon,
    AgesIcon,
    HistoryIcon,
    IdeaIcon,
    SearchIcon,
    RefreshIcon,
    StopIcon,
    BackIcon,
    ForwardIcon,
    UpIcon,
    GearIcon,
    FolderIcon,
    FileIcon,
    DownIcon,
    HomeIcon,
    DiskIcon,
    AlertIcon,
    CloseIcon,
    ClockIcon,
    MoreIcon
};
QString countText(qint64 n);
QString countNoun(qint64 n, QString noun);
QString native(const QString &path);
QString shortTime(qint64 timestamp);
QColor swatch(int i);
QIcon glyph(Glyph kind, QColor color = {});
QString fileGroup(const QString &extension);
struct Prefs {
    int mode = OnDisk, unit = 0, decimals = 1, depth = 6, minTile = 6, limit = 100;
    int bold = 10, hideMB = 0, appearance = 0, startupView = 0;
    QColor barStart{"#7dbbff"}, barEnd{"#3478f6"};
    bool readCloud = true;
    bool binary = false, bars = true, parentScale = false, hidden = true, loose = true;
    bool byName = false, cushion = true, byDepth = false, pie = true, dark = false;
    QColor accent() const { return dark ? QColor("#56a6ff") : QColor("#0676ee"); }
    QColor text() const { return dark ? QColor("#f2f3f6") : QColor("#1e2024"); }
    QColor muted() const { return dark ? QColor("#ababaf") : QColor("#696c73"); }
    QColor track() const { return dark ? QColor("#4b4c51") : QColor("#e6e6ea"); }
    QString bytes(qint64 value, bool automatic = false) const;
    QString percent(double ratio) const;
    void read();
    void write() const;
    QString stylesheet() const;
};

// Positive IDs and zero are scanner records. [Files] has a distinct ID that
// maps back to its containing folder, keeping all views in the same scope.
inline int looseId(int folder) {
    return -2 - folder;
}
inline int directory(int id) {
    return id < -1 ? looseId(id) : id;
}
struct Branch {
    QString name, key;
    int parent = -1, files = 0, folders = 0, directFiles = 0, unreadable = 0;
    qint64 allocated = 0, size = 0, directAllocated = 0, directSize = 0, modified = 0;
    qint64 ownBytes = 0;
    int ownErrors = 0;
    bool hidden = false, pending = false, cloud = false;
    QList<int> children, visible;
};

class Outline final : public QAbstractItemModel {
  public:
    explicit Outline(Prefs &prefs, QObject *parent) : QAbstractItemModel(parent), pref(prefs) {}
    Prefs &pref;
    QString root;
    QList<Branch> nodes;
    void replace(QList<Branch> branches);
    void refresh();
    bool applyBatch(const QJsonArray &batch);
    static Branch decode(const QJsonObject &o);
    int parentId(int id) const { return id < -1 ? directory(id) : nodes[id].parent; }
    QString name(int id) const { return id < -1 ? "[Files]" : nodes[id].name; }
    QString path(int id) const;
    qint64 metric(int id) const;
    QString label(int id) const;
    double share(int id, bool parent) const;
    QList<int> parts(int id, qint64 &hidden) const;
    QModelIndex item(int id) const;
    static int id(const QModelIndex &index) {
        return index.isValid() ? int(qintptr(index.internalId())) : -1;
    }
    QModelIndex index(int row, int column, const QModelIndex &parent = {}) const override;
    QModelIndex parent(const QModelIndex &index) const override;
    int columnCount(const QModelIndex & = {}) const override { return 1; }
    int rowCount(const QModelIndex &parent = {}) const override;
    QVariant data(const QModelIndex &index, int role) const override;

  private:
    void arrange();
    void arrangeChildren(int id);
};

class TreeRow final : public QStyledItemDelegate {
    const Outline &tree;

  public:
    TreeRow(const Outline &model, QObject *parent) : QStyledItemDelegate(parent), tree(model) {}
    void paint(QPainter *, const QStyleOptionViewItem &, const QModelIndex &) const override;
    QSize sizeHint(const QStyleOptionViewItem &, const QModelIndex &) const override { return {180, 25}; }
};

struct Row {
    QString name, path, kind, key;
    int id = -1, parent = -1;
    qint64 allocated = 0, size = 0, files = 0, folders = 0, modified = 0;
    double share = 0;
    QColor color;
    QString note;
    std::optional<qint64> change;
    bool hidden = false;
    static Row file(const QJsonObject &f);
};

enum Field {
    Name,
    Allocated,
    Share,
    Logical,
    FileCount,
    FolderCount,
    Modified,
    Kind,
    Location,
    Note,
    Change
};
struct Column {
    Field field;
    QString title;
    int width;
};
class Listing final : public QAbstractTableModel {
    const Prefs &pref;

  public:
    Listing(const Prefs &prefs, QObject *p) : QAbstractTableModel(p), pref(prefs) {}
    QList<Row> rows;
    QList<Column> columns;
    int rowCount(const QModelIndex &p = {}) const override { return p.isValid() ? 0 : int(rows.size()); }
    int columnCount(const QModelIndex & = {}) const override { return int(columns.size()); }
    QVariant headerData(int section, Qt::Orientation o, int role) const override;
    QVariant data(const QModelIndex &, int role) const override;
    void set(QList<Column> headers, QList<Row> items);
    void append(QList<Row> items);
};

class SizeBar final : public QStyledItemDelegate {
    const Prefs &pref;

  public:
    SizeBar(const Prefs &prefs, QObject *p) : QStyledItemDelegate(p), pref(prefs) {}
    void paint(QPainter *, const QStyleOptionViewItem &, const QModelIndex &) const override;
};
