#pragma once
#include "SpaceMap.h"
class AnalysisPlot;

class Window final : public QMainWindow {
  public:
    Window();
    ~Window() override;
    void scan(QString path);

  protected:
    void dragEnterEvent(QDragEnterEvent *) override;
    void dropEvent(QDropEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    bool eventFilter(QObject *, QEvent *) override;

  private:
    QWidget *toolbar();
    QWidget *sidebar();
    QWidget *workspace();
    QWidget *welcomePage();
    void connectUI();
    void choose();
    void refreshRecent();
    void preferences();
    void applyPrefs();
    void fitTabs();
    void setMeasure(int mode);
    void stop();
    void welcome(QString message);
    void receive(const QJsonObject &event);
    void request(QString op, int offset = 0);
    void finishedScan();
    void updateSummary();
    void setPath();
    void enter(int id, bool record = true);
    void step(int direction);
    void showView();
    void displayList(QList<Column> headers, QList<Row> rows, int sort = -1, QString empty = {});
    void details();
    void runSearch();
    void showMatches();
    void analysis(int view);
    void activate(const QModelIndex &index);
    Row folderRow(int id) const;
    QList<Row> selection() const;
    void context(QList<Row> items, QPoint pos);
    void reveal(const Row &row);
    void preview(const Row &row);
    void issues();
    void remember();
    void forget();
    void recordChanges(const QJsonArray &previous);
    void changeSettings();
    void removeItems(QList<Row> items, bool permanent);
    void undo();
    void showStatus(QString text);
    bool scanning = false, updating = false, readingFiles = false, searching = false;
    int scope = 0, location = 0, token = 0, filesFor = -1;
    QList<int> navigation;
    QString rootPath, restorePath, status, selectPath;
    Prefs pref;
    Outline model;
    Listing listing;
    QSortFilterProxyModel proxy;
    QProcess *process = nullptr;
    QElapsedTimer elapsed;
    qint64 duration = 0;
    QJsonObject summary;
    QList<Branch> pending;
    QList<Row> direct, matches, changes;
    QJsonArray history;
    QString typeFilter;
    bool showScans = false;
    AnalysisPlot *plot;
    QPushButton *detailToggle;
    QHash<int, qint64> deltas;
    struct Trashed {
        QString original, location, key, parentKey;
    };
    QList<QList<Trashed>> trashHistory;
    QSplitter *split;
    QStackedWidget *sidePages, *mainPages, *views;
    QListWidget *recent;
    QTreeView *tree;
    QTableView *table;
    QTabBar *tabs;
    QButtonGroup *measures, *chartChoices;
    SpaceMap *map;
    QLabel *message, *title, *scanName, *scanTime, *total, *diskInfo, *fileCount, *folderCount;
    QLabel *pathInfo, *foot, *empty, *subTitle, *scanIssue, *logo;
    QProgressBar *progress, *disk;
    QFrame *issuePanel, *chartBar;
    QWidget *targets;
    QHBoxLayout *crumbs;
    QPushButton *scanButton, *action, *back, *forward, *up, *settings, *unit, *difference, *start, *restore;
    QLineEdit *search;
    QTimer searchTimer;
};
