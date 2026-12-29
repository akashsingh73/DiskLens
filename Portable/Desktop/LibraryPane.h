#pragma once
#include "Catalog.h"
#include "Lens.h"
#include <memory>

// One query and one background job per window. Switching workspaces keeps both alive.
class LibraryPane final : public QWidget {
  public:
    explicit LibraryPane(const Prefs &prefs, QWidget *quickScan);
    ~LibraryPane() override;
    QWidget *tools = new QWidget;
    std::function<void(QString)> scan;
    std::function<void()> stateChanged, catalogueChanged;
    void setScanning(bool scanning);
    void find();
    void reload();
    void cancel();
    bool prepareClose();
    bool busy() const { return bool(job); }
    bool updating() const { return job && request.action != Catalog::Action::Read; }
    bool contains(const QString &path) const;
    void openScan(const QString &path);
    std::shared_ptr<QTemporaryDir> beginScan() const;
    void saveInventory(std::shared_ptr<QTemporaryDir>, const QString &path, qint64 started, int gaps);
    bool saving() const { return !pending.isEmpty() || (job && request.action == Catalog::Action::Scan); }
    QString dbPath() const { return request.dbPath; }
    QString saveError;

  private:
    const Prefs &prefs;
    Catalog::Request request;
    Catalog::Result result;
    QQueue<Catalog::Request> pending;
    QString savedPath, savedSource, savedFolder;
    std::shared_ptr<Catalog::Progress> job;
    QThread *worker = nullptr;
    QComboBox *sources = new QComboBox, *sortBy = new QComboBox;
    QPushButton *csv = new QPushButton("Export CSV…");
    QLineEdit *search = new QLineEdit;
    QPushButton *up = new QPushButton("Up one folder");
    QTabBar *tabs = new QTabBar;
    QTreeWidget *table = new QTreeWidget;
    QLabel *stats = new QLabel, *location = new QLabel, *status = new QLabel;
    QWidget *overview = new QWidget, *scope = new QWidget, *empty = new QWidget;
    QPushButton *add = new QPushButton("Scan Drive or Folder…"), *cloud = new QPushButton("Add Cloud…"),
                *edit = new QPushButton("Edit source"), *forget = new QPushButton("Remove from Library…"),
                *index = new QPushButton("Update Index"), *verify = new QPushButton("Verify…"),
                *prev = new QPushButton("Previous"), *next = new QPushButton("Next"),
                *scanNow = new QPushButton("Scan Now"), *stop = new QPushButton("Stop");
    QTimer debounce, ticker;
    bool closing = false, scanning = false;
    Catalog::Source selected() const;
    Catalog::Source covering(const QString &path) const;
    QString date(qint64 value) const;
    void refresh(Catalog::Action action = Catalog::Action::Read, Catalog::Source source = {});
    void controls();
    void showResult(const Catalog::Request &);
    void configure(Catalog::Source source, bool adding);
    void addCloud();
    void existingRemote();
    void inventory(const QString &source, const QString &folder = {});
    void setReport(Catalog::Page page);
    void addLocation(const QString &path);
};
