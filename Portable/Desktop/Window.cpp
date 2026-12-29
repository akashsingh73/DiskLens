#include "Window.h"
#include "AnalysisPlot.h"
#include "LibraryPane.h"

namespace {
QLabel *label(QString text, QString name = {}) {
    auto *l = new QLabel(text);
    l->setTextFormat(Qt::PlainText);
    l->setObjectName(name);
    return l;
}
QPushButton *button(QString text, QString name, QString tip = {}) {
    auto *b = new QPushButton(text);
    b->setObjectName(name);
    b->setToolTip(tip);
    b->setAccessibleName(tip.isEmpty() ? text : tip);
    b->setCursor(Qt::PointingHandCursor);
    b->setIconSize({16, 16});
    return b;
}
QFrame *frame(QString name) {
    auto *f = new QFrame;
    f->setObjectName(name);
    return f;
}
QFrame *segments(QStringList labels, QButtonGroup *&group, int current) {
    auto *f = frame("segment");
    group = new QButtonGroup(f);
    auto *l = new QHBoxLayout(f);
    l->setContentsMargins(1, 1, 1, 1);
    l->setSpacing(0);
    for (int i = 0; i < labels.size(); ++i) {
        auto *b = button(labels[i], "choice");
        b->setCheckable(true);
        group->addButton(b, i);
        b->setChecked(i == current);
        l->addWidget(b);
    }
    return f;
}
const QStringList names{"Details",   "Treemap", "Chart",   "File Types",
                        "Top Files", "Ages",    "History", "Suggestions"};

void newInstance() {
    QProcess::startDetached(QCoreApplication::applicationFilePath(), {});
}
} // namespace

Window::Window() : model(pref, this), listing(pref, this), proxy(this) {
    static const auto fonts = [] {
        for (const QString weight : {"Regular", "SemiBold", "Bold"})
            QFontDatabase::addApplicationFont(":/fonts/Inter-" + weight + ".otf");
        return true;
    }();
    Q_UNUSED(fonts);
    pref.read();
    setWindowTitle("DiskLens");
    setWindowIcon(QIcon(":/DiskLens.png"));
    setAcceptDrops(true);
    resize(1280, 788);
    setMinimumSize(880, 570);
    auto *body = new QWidget;
    body->setObjectName("base");
    setCentralWidget(body);
    auto *layout = new QVBoxLayout(body);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    quickScan = targetGrid(true);
    library = new LibraryPane(pref, quickScan);
    library->scan = [this](const QString &path) { scan(path); };
    library->stateChanged = [this] { updateWorkspace(); };
    library->catalogueChanged = [this] {
        for (auto *widget : QApplication::topLevelWidgets()) {
            auto *other = dynamic_cast<Window *>(widget);
            if (other && other != this) other->library->reload();
        }
    };
    layout->addWidget(toolbar());
    split = new QSplitter;
    split->setHandleWidth(1);
    split->setChildrenCollapsible(false);
    split->addWidget(sidebar());
    mainPages = new QStackedWidget;
    mainPages->addWidget(welcomePage());
    mainPages->addWidget(workspace());
    mainPages->setMinimumWidth(555);
    split->addWidget(mainPages);
    split->setStretchFactor(0, 0);
    split->setStretchFactor(1, 1);
    const int side = QSettings().value("sidebar", int(width() * .26)).toInt();
    split->setSizes({side, width() - side});
    workspaces = new QStackedWidget;
    workspaces->addWidget(library);
    workspaces->addWidget(split);
    layout->addWidget(workspaces, 1);
    setupSearch();
    applyPrefs();
    connectUI();
    welcome("Choose a place to scan, or drop any folder onto this window.");
    const bool openScanner =
        pref.startupView == 2 || (pref.startupView == 0 && !Catalog::hasSavedSources(library->dbPath()));
    showWorkspace(openScanner);
}

Window::~Window() {
    qApp->removeEventFilter(this);
    stop();
}

void Window::closeEvent(QCloseEvent *event) {
    if (!library->prepareClose()) {
        event->ignore();
        return;
    }
    QMainWindow::closeEvent(event);
}

bool Window::inScanner() const { return workspaces->currentWidget() == split; }

void Window::showWorkspace(bool scanner) {
    if (!scanner) closeSearch();
    workspaceButtons->button(scanner ? 1 : 0)->setChecked(true);
    scanTools->setVisible(scanner);
    library->tools->setVisible(!scanner);
    for (auto *shortcut : scannerShortcuts) shortcut->setEnabled(scanner);
    workspaces->setCurrentWidget(scanner ? static_cast<QWidget *>(split) : library);
    updateWorkspace();
    if (scanner) {
        fitTabs();
        setPath();
    }
}

void Window::updateWorkspace() {
    workspaceButtons->button(0)->setText(library->updating() ? "Library …" : "Library");
    workspaceButtons->button(1)->setText(scanning ? "Scanning …" : "Scanner");
    quickScan->setEnabled(!scanning);
    library->setScanning(scanning);
    const bool indexed = library->contains(rootPath);
    const bool failed = !incomplete && (!library->saveError.isEmpty() || !indexed);
    saveScan->setVisible(!scanning && mainPages->currentIndex() == 1 && !model.nodes.isEmpty() &&
                         (!incomplete || indexed));
    saveScan->setEnabled(!library->busy());
    saveScan->setText(library->saving() ? "Saving inventory…" : failed ? "Retry Inventory" :
                      incomplete ? "Last Inventory" : "View Inventory");
    saveScan->setToolTip(library->saving() ? "Saving file metadata in Library" :
                         failed ? library->saveError + " Rescan to retry." :
                         incomplete ? "Show the previous saved inventory" : "Open the saved files in Library");
    QString name;
    if (inScanner() && scanning) name = native(rootPath);
    else if (inScanner() && mainPages->currentIndex() == 1 && !model.nodes.isEmpty())
        name = model.nodes.first().name.isEmpty() ? native(rootPath) : model.nodes.first().name;
    setWindowTitle(name.isEmpty() ? "DiskLens" : name + " — DiskLens");
}

QWidget *Window::toolbar() {
    auto *bar = frame("toolbar");
    auto *row = new QHBoxLayout(bar);
    row->setContentsMargins(10, 8, 10, 8);
    row->setSpacing(10);
    auto *switcher = segments({"Library", "Scanner"}, workspaceButtons, 0);
    workspaceButtons->button(0)->setObjectName("library");
    workspaceButtons->button(1)->setObjectName("scanner");
    workspaceButtons->button(0)->setToolTip("Saved inventories (Ctrl+Shift+L)");
    workspaceButtons->button(1)->setToolTip("Live scan (Ctrl+Shift+S)");
    for (auto b : workspaceButtons->buttons()) {
        b->setAccessibleName(b->text());
        b->setMinimumHeight(23);
    }
    connect(workspaceButtons, &QButtonGroup::idClicked, this, [this](int id) { showWorkspace(id == 1); });
    row->addWidget(switcher);
    row->addWidget(library->tools, 1);
    scanTools = new QWidget;
    auto *l = new QHBoxLayout(scanTools);
    row->addWidget(scanTools, 1);
    l->setContentsMargins(0, 0, 0, 0);
    l->setSpacing(7);
    scanButton = button("Scan  ▾", "open", "Scan a folder or disk (Ctrl+O)");
    action = button("Rescan", "action", "Rescan (Ctrl+R)");
    back = button({}, "back", "Back (Alt+Left)");
    forward = button({}, "forward", "Forward (Alt+Right)");
    up = button({}, "up", "Enclosing folder (Alt+Up)");
    settings = button({}, "settings", "Settings (Ctrl+,)");
    l->addWidget(scanButton);
    l->addWidget(action);
    l->addSpacing(8);
    for (auto *b : {back, forward, up}) {
        b->setFixedWidth(36);
        l->addWidget(b);
    }
    restore = button("Undo", "undo", "Restore the last items moved to the trash (Ctrl+Z)");
    restore->hide();
    l->addWidget(restore);
    connect(restore, &QPushButton::clicked, this, &Window::undo);
    l->addStretch();
    saveScan = button("View Inventory", "saveScan", "Open this location in Library");
    connect(saveScan, &QPushButton::clicked, this, [this] {
        if (!incomplete && (!library->saveError.isEmpty() || !library->contains(rootPath))) {
            scan(rootPath);
            return;
        }
        showWorkspace(false);
        library->openScan(rootPath);
    });
    l->addWidget(saveScan);
    searchButton = button("Search", "searchButton", "Search this scan (Ctrl+F)");
    searchButton->setMinimumWidth(130);
    searchButton->setMaximumWidth(181);
    auto *key = new QHBoxLayout(searchButton);
    key->setContentsMargins(0, 0, 9, 0);
    auto *shortcut = label("Ctrl+F", "caption");
    shortcut->setAttribute(Qt::WA_TransparentForMouseEvents);
    key->addStretch();
    key->addWidget(shortcut);
    l->addWidget(searchButton);
    row->addWidget(settings);
    auto *menu = new QMenu(scanButton);
    scanButton->setMenu(menu);
    connect(menu, &QMenu::aboutToShow, this, [this, menu] {
        menu->clear();
        menu->addAction(glyph(FolderIcon), "Choose Folder…", this, &Window::choose);
        menu->addAction(glyph(HomeIcon, pref.muted()), "Home Folder", this,
                        [this] { scan(QDir::homePath()); });
        menu->addSeparator();
        for (const auto &drive : QStorageInfo::mountedVolumes()) {
            if (!drive.isReady() || !drive.isValid() || drive.bytesTotal() <= 0) continue;
            const auto path = drive.rootPath();
            if (path.startsWith("/proc/") || path.startsWith("/sys/") || path.startsWith("/dev/")) continue;
            menu->addAction(glyph(DiskIcon, pref.muted()), native(path).replace("&", "&&"), this,
                            [this, path] { scan(path); });
        }
        menu->addSeparator();
        menu->addAction("New Window", this, [] {
            auto *w = new Window;
            w->setAttribute(Qt::WA_DeleteOnClose);
            w->show();
        });
        menu->addAction("New Instance", this, newInstance);
    });
    return bar;
}

QWidget *Window::sidebar() {
    sidePages = new QStackedWidget;
    sidePages->setMinimumWidth(290);
    sidePages->setMaximumWidth(760);
    auto *recentPage = new QWidget;
    auto *r = new QVBoxLayout(recentPage);
    r->setContentsMargins(12, 18, 12, 14);
    auto *rh = new QHBoxLayout;
    auto *recentIcon = label({});
    recentIcon->setPixmap(glyph(ClockIcon, pref.accent()).pixmap(17, 17));
    rh->addWidget(recentIcon);
    rh->addWidget(label("Recent Scans", "heading"));
    rh->addStretch();
    auto *clear = button("Clear", "link", "Clear recent scans and history");
    rh->addWidget(clear);
    r->addLayout(rh);
    recent = new QListWidget;
    recent->setObjectName("recent");
    recent->setTextElideMode(Qt::ElideMiddle);
    recent->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    r->addWidget(recent);
    sidePages->addWidget(recentPage);
    connect(clear, &QPushButton::clicked, this, &Window::forget);
    connect(recent, &QListWidget::itemClicked, this, [this](QListWidgetItem *i) {
        if (i->data(Qt::UserRole).isValid()) scan(i->data(Qt::UserRole).toString());
    });
    auto *left = new QWidget;
    auto *l = new QVBoxLayout(left);
    l->setContentsMargins(0, 10, 0, 0);
    l->setSpacing(9);
    auto *cards = new QVBoxLayout;
    cards->setContentsMargins(10, 0, 10, 0);
    issuePanel = frame("scanIssue");
    auto *issue = new QHBoxLayout(issuePanel);
    auto *mark = label({});
    mark->setPixmap(glyph(AlertIcon, QColor("#ed8928")).pixmap(18, 18));
    issue->addWidget(mark);
    scanIssue = label({});
    scanIssue->setWordWrap(true);
    issue->addWidget(scanIssue, 1);
    auto *review = button("Details", "link");
    connect(review, &QPushButton::clicked, this, &Window::issues);
    issue->addWidget(review);
    issue->setContentsMargins(0, 7, 0, 0);
    auto *card = frame("panel");
    auto *c = new QVBoxLayout(card);
    c->setContentsMargins(12, 12, 12, 12);
    c->setSpacing(8);
    auto *head = new QHBoxLayout;
    auto *badge = label({}, "badge");
    badge->setFixedSize(32, 32);
    badge->setAlignment(Qt::AlignCenter);
    badge->setPixmap(glyph(FolderIcon).pixmap(22, 22));
    head->addWidget(badge);
    auto *s = new QVBoxLayout;
    s->setSpacing(1);
    scanName = label({}, "heading");
    scanTime = label({}, "muted");
    for (auto *part : {scanName, scanTime}) {
        part->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        s->addWidget(part);
    }
    head->addLayout(s, 1);
    c->addLayout(head);
    auto *amount = new QHBoxLayout;
    total = label({}, "size");
    amount->addWidget(total, 0, Qt::AlignBaseline);
    amount->addWidget(label("on disk", "muted"), 0, Qt::AlignBaseline);
    amount->addStretch();
    c->addLayout(amount);
    difference = button({}, "link");
    c->addWidget(difference, 0, Qt::AlignLeft);
    connect(difference, &QPushButton::clicked, this, [this] { tabs->setCurrentIndex(History); });
    disk = new QProgressBar;
    disk->setFixedHeight(8);
    disk->setTextVisible(false);
    disk->setRange(0, 10000);
    makeLiveStrip();
    c->addWidget(liveStrip);
    c->addWidget(disk);
    diskInfo = label({}, "muted");
    diskInfo->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    auto *key = new QHBoxLayout;
    legend = label({}, "caption");
    legend->setTextFormat(Qt::RichText);
    key->addWidget(legend);
    diskInfo->setObjectName("caption");
    diskInfo->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    key->addWidget(diskInfo, 1);
    c->addLayout(key);
    auto *chips = new QHBoxLayout;
    fileCount = label({}, "chip");
    folderCount = label({}, "chip");
    auto chip = [&](QLabel *value, Glyph icon) {
        auto *pill = frame("chip");
        auto *row = new QHBoxLayout(pill);
        row->setContentsMargins(7, 0, 7, 0);
        row->setSpacing(3);
        auto *picture = label({});
        picture->setPixmap(glyph(icon, pref.muted()).pixmap(12, 12));
        row->addWidget(picture);
        row->addWidget(value);
        chips->addWidget(pill);
    };
    chip(fileCount, FileIcon);
    chip(folderCount, FolderIcon);
    chips->addStretch();
    c->addLayout(chips);
    cloudAction = button({}, "link");
    cloudAction->hide();
    c->addWidget(cloudAction, 0, Qt::AlignLeft);
    connect(cloudAction, &QPushButton::clicked, this, [this] {
        if (replacement)
            cancelRefresh();
        else
            refreshInPlace(true);
    });
    scanIssue->setObjectName("caption");
    c->addWidget(issuePanel);
    cards->addWidget(card);
    l->addLayout(cards);
    auto *scale = new QHBoxLayout;
    scale->setContentsMargins(9, 0, 8, 0);
    scale->addWidget(segments({"On Disk", "Size", "Files", "%"}, measures, pref.mode));
    scale->addStretch();
    unit = button({}, "plain", "Display unit");
    scale->addWidget(unit);
    l->addLayout(scale);
    tree = new QTreeView;
    tree->setObjectName("tree");
    tree->setAccessibleName("Folder tree");
    tree->setModel(&model);
    tree->setHeaderHidden(true);
    tree->setIndentation(17);
    tree->setSelectionMode(QAbstractItemView::ExtendedSelection);
    tree->setUniformRowHeights(true);
    tree->setItemDelegate(new TreeRow(model, tree));
    tree->setContextMenuPolicy(Qt::CustomContextMenu);
    tree->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    l->addWidget(tree, 1);
    sidePages->addWidget(left);
    return sidePages;
}

QWidget *Window::welcomePage() {
    auto *page = new QWidget;
    auto *l = new QVBoxLayout(page);
    l->setSpacing(12);
    l->addStretch();
    logo = label({});
    logo->setPixmap(windowIcon().pixmap(100, 100));
    title = label("DiskLens", "title");
    message = label({}, "muted");
    message->setWordWrap(true);
    message->setAlignment(Qt::AlignCenter);
    message->setFixedWidth(490);
    message->setMinimumHeight(36);
    progress = new QProgressBar;
    progress->setRange(0, 0);
    progress->setFixedSize(300, 7);
    targets = targetGrid(false);
    for (QWidget *w : QList<QWidget *>{logo, title, message, progress, targets})
        l->addWidget(w, 0, Qt::AlignCenter);
    l->addStretch();
    return page;
}

QWidget *Window::targetGrid(bool compact) {
    auto *gridHost = new QWidget;
    auto *grid = new QGridLayout(gridHost);
    grid->setContentsMargins(0, 6, 0, 0);
    grid->setSpacing(12);
    auto target = [&](int i, QString name, QString detail, Glyph icon, QString path) {
        auto *b = button({}, i == 3 ? (compact ? "chooseQuickScan" : "start") : "quickTarget", name);
        b->setProperty("target", true);
        b->setFixedHeight(106);
        if (compact)
            b->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        else
            b->setFixedWidth(236);
        auto *content = new QVBoxLayout(b);
        content->setContentsMargins(14, 12, 14, 12);
        content->setSpacing(2);
        auto *mark = label({});
        auto color = swatch(QList<int>{0, 4, 5, 1}[i]);
        mark->setFixedSize(32, 32);
        mark->setAlignment(Qt::AlignCenter);
        mark->setPixmap(glyph(icon, color).pixmap(21, 21));
        mark->setStyleSheet("QLabel {background:rgba(" + QString::number(color.red()) + "," +
                            QString::number(color.green()) + "," + QString::number(color.blue()) +
                            ",32);border-radius:8px;}");
        content->addWidget(mark);
        content->addSpacing(6);
        content->addWidget(label(name, "heading"));
        auto *subtitle = label(fontMetrics().elidedText(detail, Qt::ElideMiddle, compact ? 168 : 205), "muted");
        subtitle->setToolTip(detail);
        content->addWidget(subtitle);
        for (auto *child : b->findChildren<QLabel *>())
            child->setAttribute(Qt::WA_TransparentForMouseEvents);
        grid->addWidget(b, compact ? 0 : i / 2, compact ? i : i % 2);
        if (i == 3)
            connect(b, &QPushButton::clicked, this, &Window::choose);
        else
            connect(b, &QPushButton::clicked, this, [this, path] { scan(path); });
    };
    const auto volume = QStorageInfo::root();
    target(0, "Home Folder", native(QDir::homePath()), HomeIcon, QDir::homePath());
#ifdef Q_OS_WIN
    const auto applications =
        QDir::fromNativeSeparators(qEnvironmentVariable("ProgramFiles", "C:/Program Files"));
#else
    const QString applications = "/usr/share/applications";
#endif
    target(1, "Applications", native(applications), MapIcon, applications);
    target(2, "Startup Disk",
           pref.bytes(volume.bytesAvailable(), true) + " free of " + pref.bytes(volume.bytesTotal(), true),
           DiskIcon, volume.rootPath());
    target(3, "Choose Folder…", "Any folder or disk", DetailIcon, {});
    return gridHost;
}
QWidget *Window::workspace() {
    auto *page = new QWidget;
    auto *l = new QVBoxLayout(page);
    l->setSpacing(0);
    l->setContentsMargins(0, 0, 0, 0);
    auto *header = frame("pathStrip");
    auto *h = new QVBoxLayout(header);
    h->setContentsMargins(9, 6, 9, 6);
    h->setSpacing(4);
    auto *path = new QHBoxLayout;
    crumbs = new QHBoxLayout;
    crumbs->setSpacing(1);
    path->addLayout(crumbs);
    path->addStretch();
    pathInfo = label({}, "muted");
    pathInfo->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    pathInfo->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    path->addWidget(pathInfo, 8);
    h->addLayout(path);
    tabs = new QTabBar;
    tabs->setObjectName("views");
    tabs->setExpanding(false);
    tabs->setDrawBase(false);
    tabs->setIconSize({15, 15});
    for (int i = 0; i < names.size(); ++i) {
        tabs->addTab(glyph(Glyph(i)), names[i]);
        tabs->setTabToolTip(i, names[i] + " (Ctrl+" + QString::number(i + 1) + ")");
        tabs->setAccessibleTabName(i, names[i]);
    }
    tabs->setCurrentIndex(qBound(0, QSettings().value("view", 0).toInt(), 7));
    h->addWidget(tabs);
    l->addWidget(header);
    chartBar = frame("subhead");
    auto *sub = new QHBoxLayout(chartBar);
    sub->setContentsMargins(16, 10, 16, 10);
    chartIcon = label({});
    sub->addWidget(chartIcon);
    subTitle = label({}, "heading");
    subTitle->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    sub->addWidget(subTitle, 1);
    detailToggle = button({}, "plain");
    sub->addWidget(detailToggle);
    connect(detailToggle, &QPushButton::clicked, this, [this] {
        if (tabs->currentIndex() == History)
            showScans = !showScans;
        else
            typeFilter.clear();
        showView();
    });
    sub->addWidget(segments({"Pie", "Bar"}, chartChoices, pref.pie ? 0 : 1));
    l->addWidget(chartBar);
    plot = new AnalysisPlot(pref);
    plot->hide();
    plot->select = [this](QString group) {
        typeFilter = group;
        showView();
    };
    l->addWidget(plot);
    changeSummary = frame("changeSummary");
    auto *changeLine = new QHBoxLayout(changeSummary);
    changeLine->setContentsMargins(16, 4, 14, 10);
    changeLine->setSpacing(6);
    changeLine->addStretch();
    changeSummary->hide();
    l->addWidget(changeSummary);
    views = new QStackedWidget;
    table = new QTableView;
    table->setObjectName("results");
    proxy.setSourceModel(&listing);
    proxy.setSortRole(Qt::UserRole);
    proxy.setSortCaseSensitivity(Qt::CaseInsensitive);
    table->setModel(&proxy);
    table->setIconSize({16, 16});
    table->setEditTriggers(QAbstractItemView::NoEditTriggers);
    table->setAlternatingRowColors(true);
    table->setShowGrid(false);
    table->setHorizontalScrollMode(QAbstractItemView::ScrollPerPixel);
    table->setWordWrap(false);
    table->setSelectionBehavior(QAbstractItemView::SelectRows);
    table->setSelectionMode(QAbstractItemView::ExtendedSelection);
    table->verticalHeader()->hide();
    table->verticalHeader()->setSectionResizeMode(QHeaderView::Fixed);
    table->verticalHeader()->setDefaultSectionSize(27);
    table->horizontalHeader()->setDefaultAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    table->horizontalHeader()->setContextMenuPolicy(Qt::CustomContextMenu);
    table->horizontalHeader()->setMinimumSectionSize(72);
    table->setContextMenuPolicy(Qt::CustomContextMenu);
    table->setTextElideMode(Qt::ElideMiddle);
    table->setSortingEnabled(true);
    map = new SpaceMap(model);
    empty = label({}, "muted");
    empty->setAlignment(Qt::AlignCenter);
    empty->setWordWrap(true);
    empty->setMargin(24);
    review = new QScrollArea;
    review->setWidgetResizable(true);
    review->setFrameShape(QFrame::NoFrame);
    review->setObjectName("review");
    review->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    views->addWidget(review);
    views->addWidget(table);
    views->addWidget(map);
    views->addWidget(empty);
    l->addWidget(views, 1);
    foot = label({}, "status");
    foot->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    l->addWidget(foot);
    return page;
}

void Window::fitTabs() {
    int available = tabs->width();
    int full = 0;
    for (const auto &name : names)
        full += tabs->fontMetrics().horizontalAdvance(name) + 44;
    for (int i = 0; i < names.size(); ++i) {
        bool chosen = tabs->currentIndex() == i;
        tabs->setTabText(i, available >= full || chosen ? names[i] : QString());
        tabs->setTabIcon(i, glyph(Glyph(i), chosen ? pref.accent() : pref.muted()));
    }
}
void Window::resizeEvent(QResizeEvent *e) {
    QMainWindow::resizeEvent(e);
    if (searchPanel && searchPanel->isVisible()) placeSearch();
    QTimer::singleShot(0, this, [this] {
        fitTabs();
        setPath();
    });
}
bool Window::eventFilter(QObject *object, QEvent *e) {
    if (e->type() == QEvent::Resize && object == table->viewport()) fitNameColumn();
    if (object == this && e->type() == QEvent::WindowActivate && !scanning && !replacement &&
        !trashHistory.isEmpty() && syncUndo())
        refreshInPlace();
    if (e->type() == QEvent::MouseButtonPress && isActiveWindow() && inScanner()) {
        auto button = static_cast<QMouseEvent *>(e)->button();
        if (button == Qt::BackButton || button == Qt::ForwardButton) {
            if (auto *widget = qobject_cast<QWidget *>(object); widget && widget->window() == this) {
                (button == Qt::BackButton ? back : forward)->click();
                return true;
            }
        }
    }
    if (searchPanel && searchPanel->isVisible()) {
        if (e->type() == QEvent::MouseButtonPress) {
            auto *w = qobject_cast<QWidget *>(object);
            if (w && w->window() == this && w != searchButton && w != searchPanel &&
                !searchPanel->isAncestorOf(w))
                closeSearch();
        }
        if ((object == search || object == hits) && e->type() == QEvent::KeyPress) {
            int key = static_cast<QKeyEvent *>(e)->key();
            if (key == Qt::Key_Escape) {
                closeSearch();
                tree->setFocus();
                return true;
            }
            if (key == Qt::Key_Down || key == Qt::Key_Up) {
                if (hits->count())
                    hits->setCurrentRow(
                        qBound(0, hits->currentRow() + (key == Qt::Key_Down ? 1 : -1), hits->count() - 1));
                return true;
            }
            if (key == Qt::Key_Return || key == Qt::Key_Enter) {
                chooseMatch(hits->currentRow());
                return true;
            }
        }
    }
    return QMainWindow::eventFilter(object, e);
}
void Window::dragEnterEvent(QDragEnterEvent *e) {
    if (scanning || !e->mimeData()->hasUrls()) return;
    if (QFileInfo(e->mimeData()->urls().first().toLocalFile()).isDir()) e->acceptProposedAction();
}
void Window::dropEvent(QDropEvent *e) {
    if (scanning || !e->mimeData()->hasUrls()) return;
    auto path = e->mimeData()->urls().first().toLocalFile();
    if (QFileInfo(path).isDir()) {
        e->acceptProposedAction();
        scan(path);
    }
}
void Window::applyPrefs() {
    setStyleSheet(pref.stylesheet());
    measures->button(pref.mode)->setChecked(true);
    chartChoices->button(pref.pie ? 0 : 1)->setChecked(true);
    auto c = pref.muted();
    searchButton->setIcon(glyph(SearchIcon, c));
    scanButton->setIcon(glyph(SearchIcon, c));
    action->setIcon(glyph(scanning ? StopIcon : RefreshIcon, c));
    back->setIcon(glyph(BackIcon, c));
    forward->setIcon(glyph(ForwardIcon, c));
    up->setIcon(glyph(UpIcon, c));
    settings->setIcon(glyph(GearIcon, c));
    unit->setText(pref.unit ? pref.bytes(1).section(' ', -1) + " ▾" : "Auto ▾");
    fitTabs();
}
void Window::showStatus(QString text) {
    status = text;
    foot->setText(text);
    foot->setToolTip(text.toHtmlEscaped());
}
void Window::connectUI() {
    connect(split, &QSplitter::splitterMoved, this, [this](int x) {
        QSettings().setValue("sidebar", x);
        fitTabs();
        setPath();
    });
    tick.setInterval(500);
    connect(&tick, &QTimer::timeout, this, &Window::displayProgress);
    connect(settings, &QPushButton::clicked, this, &Window::preferences);
    connect(action, &QPushButton::clicked, this, [this] {
        if (scanning) {
            stopKeepingResults();
        } else
            scan(rootPath);
    });
    connect(measures, &QButtonGroup::idClicked, this, &Window::setMeasure);
    connect(chartChoices, &QButtonGroup::idClicked, this, [this](int n) {
        pref.pie = !n;
        changeSettings();
    });
    connect(unit, &QPushButton::clicked, this, [this] {
        QMenu m(this);
        const QStringList units = pref.binary ? QStringList{"Auto", "B", "KiB", "MiB", "GiB", "TiB", "PiB"}
                                              : QStringList{"Auto", "B", "KB", "MB", "GB", "TB", "PB"};
        for (int i = 0; i < units.size(); ++i) {
            auto *a = m.addAction(units[i], this, [this, i] {
                pref.unit = i;
                changeSettings();
            });
            a->setCheckable(true);
            a->setChecked(pref.unit == i);
        }
        m.exec(unit->mapToGlobal(QPoint(0, unit->height())));
    });
    connect(back, &QPushButton::clicked, this, [this] { step(-1); });
    connect(forward, &QPushButton::clicked, this, [this] { step(1); });
    connect(up, &QPushButton::clicked, this, [this] {
        if (scope) enter(model.parentId(scope));
    });
    connect(tree->selectionModel(), &QItemSelectionModel::currentChanged, this, [this](QModelIndex i) {
        if (i.isValid() && !updating) enter(Outline::id(i));
    });
    connect(tabs, &QTabBar::currentChanged, this, [this](int i) {
        if (updating) return;
        QSettings().setValue("view", i);
        closeSearch();
        fitTabs();
        showView();
    });
    qApp->installEventFilter(this);
    connect(table, &QTableView::activated, this, &Window::activate);
    connect(table->horizontalHeader(), &QHeaderView::sortIndicatorChanged, this,
            [this](int column, Qt::SortOrder order) {
                if (listView < 0 || column < 0 || column >= listing.columns.size() ||
                    !table->updatesEnabled())
                    return;
                QSettings prefs;
                auto key = QString("sort/%1/").arg(listView);
                prefs.setValue(key + "field", int(listing.columns[column].field));
                prefs.setValue(key + "ascending", order == Qt::AscendingOrder);
            });
    connect(table->horizontalHeader(), &QHeaderView::sectionResized, this,
            [this](int column, int, int width) {
                if (listView < 0 || column <= 0 || column >= listing.columns.size() ||
                    !table->updatesEnabled())
                    return;
                fitNameColumn();
                if (width < 72) return;
                QSettings().setValue(QString("width/%1/%2").arg(listView).arg(listing.columns[column].field),
                                     width);
            });
    connect(table->horizontalHeader(), &QHeaderView::customContextMenuRequested, this, [this](QPoint pos) {
        QMenu m(this);
        for (int i = 1; i < listing.columns.size(); ++i) {
            auto *a = m.addAction(listing.columns[i].title, this, [this, i] {
                bool hide = !table->isColumnHidden(i);
                table->setColumnHidden(i, hide);
                fitNameColumn();
                QSettings().setValue(QString("columns/%1/%2").arg(listView).arg(listing.columns[i].field),
                                     hide);
            });
            a->setCheckable(true);
            a->setChecked(!table->isColumnHidden(i));
        }
        m.addSeparator();
        m.addAction("Reset Columns", this, [this] {
            QSettings prefs;
            for (auto group : {"sort", "width", "columns"})
                prefs.remove(QString("%1/%2").arg(group).arg(listView));
            showView();
        });
        m.exec(table->horizontalHeader()->mapToGlobal(pos));
    });
    for (auto *v : QList<QAbstractItemView *>{tree, table})
        connect(v, &QAbstractItemView::customContextMenuRequested, this, [this, v](QPoint pt) {
            auto index = v->indexAt(pt);
            if (!index.isValid() || scanning) return;
            v->setFocus();
            if (!v->selectionModel()->isSelected(index)) v->setCurrentIndex(index);
            context(selection(), v->viewport()->mapToGlobal(pt));
        });
    map->navigate = [this](int id) {
        if (id < 0) tabs->setCurrentIndex(Details);
        enter(id);
    };
    map->menu = [this](int id, QPoint pt) {
        if (!scanning) context({folderRow(id)}, pt);
    };
    map->hint = [this](QString text) { foot->setText(text.isEmpty() ? status : text); };
    auto shortcut = [this](QString keys, auto fn) {
        connect(new QShortcut(QKeySequence(keys), this), &QShortcut::activated, this, fn);
    };
    shortcut("Ctrl+O", [this] {
        if (!scanning) choose();
    });
    shortcut("Ctrl+R", [this] {
        if (!inScanner()) library->reload();
        else if (!scanning && action->isEnabled()) action->click();
    });
    shortcut("Ctrl+.", [this] {
        if (!inScanner())
            library->cancel();
        else if (scanning)
            action->click();
        else if (readingCloud)
            cancelRefresh();
    });
    shortcut("Ctrl+Shift+H", [this] {
        if (!scanning) scan(QDir::homePath());
    });
    shortcut("Ctrl+Shift+L", [this] { showWorkspace(false); });
    shortcut("Ctrl+Shift+S", [this] { showWorkspace(true); });
    shortcut("Ctrl+F", [this] {
        if (inScanner()) openSearch();
        else library->find();
    });
    shortcut("Ctrl+,", [this] { preferences(); });
    shortcut("Ctrl+N", [] {
        auto *w = new Window;
        w->setAttribute(Qt::WA_DeleteOnClose);
        w->show();
    });
    shortcut("Ctrl+Alt+N", newInstance);
    auto scanShortcut = [this](QString keys, auto fn) {
        auto *item = new QShortcut(QKeySequence(keys), this);
        scannerShortcuts.append(item);
        connect(item, &QShortcut::activated, this, fn);
    };
    scanShortcut("Ctrl+Shift+.", [this] {
        pref.hidden = !pref.hidden;
        changeSettings();
    });
    scanShortcut("Ctrl+Shift+Up", [this] { enter(0); });
    scanShortcut("Ctrl+[", [this] { back->click(); });
    scanShortcut("Ctrl+]", [this] { forward->click(); });
    scanShortcut("Ctrl+Up", [this] { up->click(); });
    scanShortcut("Alt+Left", [this] { back->click(); });
    scanShortcut("Alt+Right", [this] { forward->click(); });
    scanShortcut("Alt+Up", [this] { up->click(); });
    scanShortcut("Ctrl+Z", [this] {
        if (!search->hasFocus()) undo();
    });
    scanShortcut("Ctrl+Shift+C", [this] {
        QStringList paths;
        for (const auto &row : selection())
            if (!row.path.isEmpty()) paths << native(row.path);
        if (!paths.isEmpty()) QApplication::clipboard()->setText(paths.join('\n'));
    });
    scanShortcut("Ctrl+Return", [this] {
        const auto items = selection();
        if (items.size() == 1 && !items.first().key.isEmpty()) reveal(items.first());
    });
    scanShortcut("Delete", [this] {
        if (tree->hasFocus() || table->hasFocus()) removeItems(selection(), false);
    });
    scanShortcut("Shift+Delete", [this] {
        if (tree->hasFocus() || table->hasFocus()) removeItems(selection(), true);
    });
    scanShortcut("Space", [this] {
        auto items = selection();
        if (items.size() == 1 && !search->hasFocus()) preview(items.first());
    });
    for (int i = 0; i < names.size(); ++i)
        shortcut("Ctrl+" + QString::number(i + 1), [this, i] {
            if (model.nodes.isEmpty()) return;
            showWorkspace(true);
            tabs->setCurrentIndex(i);
        });
}

void Window::choose() {
    auto path = QFileDialog::getExistingDirectory(
        this, "Scan a folder", rootPath, QFileDialog::ShowDirsOnly | QFileDialog::DontResolveSymlinks);
    if (!path.isEmpty()) scan(path);
}
void Window::setMeasure(int mode) {
    pref.mode = mode;
    changeSettings();
}
void Window::changeSettings() {
    pref.write();
    for (auto *widget : QApplication::topLevelWidgets()) {
        if (auto *window = dynamic_cast<Window *>(widget)) window->reloadSettings();
    }
}
void Window::reloadSettings() {
    pref.read();
    applyPrefs();
    if (model.nodes.isEmpty()) return;
    updating = true;
    QList<int> expanded;
    for (QModelIndex i = model.item(0); i.isValid(); i = tree->indexBelow(i))
        if (tree->isExpanded(i)) expanded.append(Outline::id(i));
    model.refresh();
    for (int i : expanded)
        tree->expand(model.item(i));
    updating = false;
    updateSummary();
    int target = scope;
    for (int i = scope; i != -1; i = model.parentId(i))
        if (!model.item(i).isValid()) target = model.parentId(i);
    bool reopen = searchPanel->isVisible();
    enter(target, false);
    if (reopen) openSearch();
}

void Window::setPath() {
    if (model.nodes.isEmpty() || scope == -1 || directory(scope) >= model.nodes.size()) return;
    while (auto *item = crumbs->takeAt(0)) {
        item->widget()->hide();
        item->widget()->deleteLater();
        delete item;
    }
    const auto &b = model.nodes[directory(scope)];
    const bool files = scope < 0;
    auto bytes = pref.bytes(files ? b.directAllocated : b.allocated);
    auto text = bytes + " on disk  ·  " + countNoun(files ? b.directFiles : b.files, "file") + "  ·  " +
                countNoun(files ? 0 : b.folders, "folder");
    pathInfo->setText(text);
    pathInfo->setToolTip(text);
    QList<int> chain;
    for (int i = scope; i != -1; i = model.parentId(i))
        chain.prepend(i);
    int space = qMax(180, mainPages->width() - 345);
    int first = chain.size() - 1;
    int used = qMin(220, fontMetrics().horizontalAdvance(model.name(scope))) + 72;
    while (first > 0) {
        int need = qMin(160, fontMetrics().horizontalAdvance(model.name(chain[first - 1]))) + 39;
        if (used + need > space) break;
        --first;
        used += need;
    }
    if (first > 0) {
        auto *more = button("…", "plain", "Enclosing folders");
        auto *m = new QMenu(more);
        more->setMenu(m);
        for (int i = 0; i < first; ++i) {
            int ancestor = chain[i];
            m->addAction(model.name(ancestor).replace("&", "&&"), this,
                         [this, ancestor] { enter(ancestor); });
        }
        crumbs->addWidget(more);
    }
    for (int n = first; n < chain.size(); ++n) {
        int id = chain[n];
        if (n > first) {
            auto *sep = label({});
            sep->setPixmap(glyph(ForwardIcon, pref.muted()).pixmap(12, 12));
            crumbs->addWidget(sep);
        }
        auto name = fontMetrics().elidedText(model.name(id), Qt::ElideMiddle,
                                             qMin(space - 64, id == scope ? 220 : 160));
        auto *piece = button(name.replace("&", "&&"), "plain", native(model.path(id)).toHtmlEscaped());
        if (id == scope) piece->setStyleSheet("font-weight:600");
        if (n == first) piece->setIcon(glyph(FolderIcon));
        connect(piece, &QPushButton::clicked, this, [this, id] { enter(id); });
        crumbs->addWidget(piece);
        piece->show();
    }
}

void Window::step(int direction) {
    int dest = location + direction;
    if (dest >= 0 && dest < navigation.size()) {
        location = dest;
        enter(navigation[dest], false);
    }
}

void Window::enter(int id, bool record) {
    if (id == -1 || directory(id) >= model.nodes.size()) return;
    if (scanning && record) restorePath.clear();
    updating = true;
    closeSearch();
    if (record && (navigation.isEmpty() || id != scope)) {
        navigation.resize(navigation.isEmpty() ? 0 : location + 1);
        navigation.append(id);
        location = navigation.size() - 1;
    }
    if (directory(id) != directory(scope)) {
        filesFor = -1;
        direct.clear();
    }
    scope = id;
    back->setEnabled(location > 0);
    forward->setEnabled(location + 1 < navigation.size());
    up->setEnabled(id != 0);
    QModelIndex index = model.item(id);
    if (index.isValid() && (tree->currentIndex() != index || !tree->selectionModel()->isSelected(index))) {
        for (auto parent = index.parent(); parent.isValid(); parent = parent.parent())
            tree->expand(parent);
        tree->setCurrentIndex(index);
        tree->scrollTo(index);
    }
    if (id < 0 && tabs->currentIndex() != Details) {
        tabs->setCurrentIndex(Details);
        fitTabs();
    }
    updating = false;
    setPath();
    showView();
}
