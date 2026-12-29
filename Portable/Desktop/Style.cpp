#include "Lens.h"

QString countText(qint64 n) {
    return QLocale().toString(n);
}
QString countNoun(qint64 n, QString noun) {
    return countText(n) + " " + noun + (n == 1 ? "" : "s");
}
QString native(const QString &path) {
    return QDir::toNativeSeparators(path);
}
QString shortTime(qint64 timestamp) {
    if (!timestamp) return "—";
    const auto dt = QDateTime::fromSecsSinceEpoch(timestamp);
    return QLocale().toString(dt, "d MMM yy  HH:mm");
}

QColor swatch(int i) {
    static const QColor colors[] = {
        QColor::fromHsvF(.60, .68, .93), QColor::fromHsvF(.08, .72, .97), QColor::fromHsvF(.43, .62, .74),
        QColor::fromHsvF(.96, .58, .92), QColor::fromHsvF(.74, .50, .88), QColor::fromHsvF(.51, .72, .76),
        QColor::fromHsvF(.13, .74, .95), QColor::fromHsvF(.67, .52, .86), QColor::fromHsvF(.02, .55, .86),
        QColor::fromHsvF(.27, .55, .72), QColor::fromHsvF(.55, .55, .92), QColor::fromHsvF(.85, .45, .85)};
    return i < 0 ? QColor("#97989f") : colors[i % 12];
}

QString fileGroup(const QString &extension) {
    static const QHash<QString, QString> names = [] {
        QHash<QString, QString> map;
        auto add = [&](QString label, QString list) {
            for (const auto &ext : list.split(' '))
                map["." + ext] = label;
        };
        add("Images", "png gif heic heif jpg jpeg tif tiff bmp webp raw dng svg psd avif ico");
        add("Video", "mp4 mov m4v mpg mpeg mkv avi webm wmv vob");
        add("Audio", "wav aac mp3 flac ogg m4a aiff opus");
        add("Documents", "txt text pdf md rtf doc docx ppt pptx xls xlsx csv epub odt pages numbers key");
        add("Archives", "zip rar 7z bz2 gz tar tgz xz zst iso dmg cab");
        add("Applications", "exe com dll msi deb rpm appimage so dylib pkg apk");
        add("Code", "swift go c h cpp cc hpp js jsx ts tsx py rb java cs rs html css sh sql php kt");
        add("Data", "json yaml xml bin dat db sqlite sqlite3 log plist");
        return map;
    }();
    return names.value(extension.toLower(), "Other");
}

// Stroke icons share the same optical size on high-DPI and standard displays.
QIcon glyph(Glyph kind, QColor color) {
    if (!color.isValid()) color = "#71737a";
    static QHash<quint64, QIcon> cache;
    quint64 key = (quint64(kind) << 32) | color.rgba();
    if (cache.contains(key)) return cache.value(key);
    QPixmap pix(72, 72);
    pix.fill(Qt::transparent);
    QPainter p(&pix);
    p.scale(3, 3);
    p.setRenderHint(QPainter::Antialiasing);
    p.setPen(QPen(color, 1.8, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    auto line = [&](int a, int b, int c, int d) { p.drawLine(a, b, c, d); };
    auto box = [&](int x, int y, int w, int h) { p.drawRoundedRect(QRectF(x, y, w, h), 2, 2); };
    auto circle = [&](int x, int y, int r) { p.drawEllipse(QPointF(x, y), r, r); };
    switch (kind) {
    case DetailIcon:
    case TopIcon:
        if (kind == DetailIcon) box(2, 4, 20, 16);
        for (int y : {7, 12, 17}) {
            line(6, y, 7, y);
            line(10, y, 18, y);
        }
        break;
    case MapIcon:
        box(2, 3, 20, 18);
        line(11, 3, 11, 21);
        line(2, 14, 11, 14);
        line(11, 10, 22, 10);
        line(16, 10, 16, 21);
        break;
    case ChartIcon:
        p.drawArc(QRectF(3, 3, 18, 18), 90 * 16, 270 * 16);
        line(12, 3, 12, 12);
        line(12, 12, 21, 12);
        p.drawArc(QRectF(4, 2, 18, 18), 0, 90 * 16);
        line(14, 2, 14, 9);
        line(14, 9, 22, 9);
        break;
    case TypeIcon:
        box(7, 6, 13, 16);
        line(4, 17, 3, 17);
        line(3, 17, 3, 2);
        line(3, 2, 16, 2);
        line(10, 11, 17, 11);
        line(10, 15, 16, 15);
        break;
    case AgesIcon:
    case ClockIcon:
        circle(12, 12, 9);
        line(12, 6, 12, 12);
        line(12, 12, 16, 14);
        break;
    case HistoryIcon:
        line(3, 3, 3, 20);
        line(3, 20, 22, 20);
        line(6, 15, 11, 9);
        line(11, 9, 15, 12);
        line(15, 12, 21, 5);
        break;
    case IdeaIcon:
        p.drawArc(QRectF(5, 2, 14, 14), -46 * 16, 272 * 16);
        line(7, 14, 9, 18);
        line(17, 14, 15, 18);
        line(9, 18, 15, 18);
        line(10, 21, 14, 21);
        break;
    case SearchIcon:
        circle(10, 10, 7);
        line(15, 15, 21, 21);
        break;
    case RefreshIcon:
        p.drawArc(QRectF(4, 5, 16, 16), 90 * 16, 295 * 16);
        line(9, 2, 13, 5);
        line(13, 5, 9, 8);
        break;
    case StopIcon:
        circle(12, 12, 10);
        p.setBrush(color);
        box(9, 9, 6, 6);
        break;
    case BackIcon:
        line(15, 5, 8, 12);
        line(8, 12, 15, 19);
        break;
    case ForwardIcon:
        line(9, 5, 16, 12);
        line(16, 12, 9, 19);
        break;
    case DownIcon:
        line(5, 9, 12, 16);
        line(12, 16, 19, 9);
        break;
    case UpIcon:
        line(12, 4, 12, 20);
        line(5, 11, 12, 4);
        line(12, 4, 19, 11);
        break;
    case GearIcon:
        circle(12, 12, 7);
        circle(12, 12, 2);
        for (int a = 0; a < 8; ++a) {
            line(12, 2, 12, 5);
            p.translate(12, 12);
            p.rotate(45);
            p.translate(-12, -12);
        }
        break;
    case FolderIcon: {
        p.setPen(Qt::NoPen);
        p.setBrush(QColor("#409de7"));
        box(1, 4, 10, 7);
        box(1, 6, 22, 14);
        QLinearGradient g(0, 8, 0, 21);
        g.setColorAt(0, QColor("#83d7ff"));
        g.setColorAt(1, QColor("#39a0ef"));
        p.setBrush(g);
        box(1, 8, 22, 13);
        break;
    }
    case FileIcon:
        box(5, 2, 14, 20);
        line(8, 9, 16, 9);
        line(8, 13, 16, 13);
        line(8, 17, 13, 17);
        break;
    case HomeIcon:
        line(2, 12, 12, 3);
        line(12, 3, 22, 12);
        line(5, 10, 5, 21);
        line(5, 21, 19, 21);
        line(19, 10, 19, 21);
        box(10, 14, 4, 7);
        break;
    case DiskIcon:
        box(2, 5, 20, 14);
        line(3, 13, 21, 13);
        line(6, 16, 7, 16);
        break;
    case AlertIcon:
        circle(12, 12, 9);
        line(12, 7, 12, 13);
        p.drawPoint(12, 17);
        break;
    case CloseIcon:
        line(6, 6, 18, 18);
        line(18, 6, 6, 18);
        break;
    case MoreIcon:
        for (int x : {5, 12, 19})
            circle(x, 12, 1);
        break;
    }
    p.end();
    return cache[key] = QIcon(pix);
}

QString Prefs::bytes(qint64 value, bool automatic) const {
    static const char *decimal[] = {"B", "KB", "MB", "GB", "TB", "PB", "EB"};
    static const char *iec[] = {"B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"};
    const double step = binary ? 1024 : 1000;
    int index = automatic ? -1 : unit - 1;
    if (index < 0) {
        index = 0;
        while (index < 6 && std::abs(double(value)) >= std::pow(step, index + 1))
            ++index;
    }
    if (!index) return countText(value) + " B";
    return QLocale().toString(value / std::pow(step, index), 'f', decimals) + " " +
           (binary ? iec : decimal)[index];
}
QString Prefs::percent(double ratio) const {
    return QLocale().toString(100 * ratio, 'f', decimals) + " %";
}

void Prefs::read() {
    QSettings s;
    auto load = [&](QString name, int fallback, int min, int max) {
        return std::clamp(s.value(name, fallback).toInt(), min, max);
    };
    barStart = s.value("barStart", QColor("#7dbbff")).value<QColor>();
    barEnd = s.value("barEnd", QColor("#3478f6")).value<QColor>();
    readCloud = s.value("readCloud", true).toBool();
    mode = load("mode", 0, 0, 3);
    unit = load("unit", 0, 0, 6);
    decimals = load("decimals", 1, 0, 3);
    depth = load("depth", 6, 1, 12);
    minTile = load("minTile", 6, 2, 40);
    limit = load("limit", 100, 10, 2000);
    bold = load("bold", 10, 0, 100);
    hideMB = load("hideMB", 0, 0, 1000000);
    appearance = load("appearance", 0, 0, 2);
    startupView = load("startupView", 0, 0, 2);
    binary = s.value("binary", false).toBool();
    bars = s.value("bars", true).toBool();
    parentScale = s.value("parentScale", false).toBool();
    hidden = s.value("hidden", true).toBool();
    loose = s.value("loose", true).toBool();
    byName = s.value("byName", false).toBool();
    cushion = s.value("cushion", true).toBool();
    byDepth = s.value("byDepth", false).toBool();
    pie = s.value("pie", true).toBool();
    dark = appearance == 2 ||
           (appearance == 0 && QApplication::palette().color(QPalette::Window).lightness() < 128);
}

void Prefs::write() const {
    QSettings s;
    s.setValue("barStart", barStart);
    s.setValue("barEnd", barEnd);
    s.setValue("readCloud", readCloud);
    s.setValue("mode", mode);
    s.setValue("unit", unit);
    s.setValue("decimals", decimals);
    s.setValue("depth", depth);
    s.setValue("minTile", minTile);
    s.setValue("limit", limit);
    s.setValue("bold", bold);
    s.setValue("hideMB", hideMB);
    s.setValue("appearance", appearance);
    s.setValue("startupView", startupView);
    s.setValue("binary", binary);
    s.setValue("bars", bars);
    s.setValue("parentScale", parentScale);
    s.setValue("hidden", hidden);
    s.setValue("loose", loose);
    s.setValue("byName", byName);
    s.setValue("cushion", cushion);
    s.setValue("byDepth", byDepth);
    s.setValue("pie", pie);
}
QString Prefs::stylesheet() const {
    return QString(R"(
        QWidget { color:@ink; font-size:13px; font-family:"Inter"; }
        QMainWindow, QDialog, QWidget#base, QAbstractItemView, QMenu { background:@base; }
        QLabel { background:transparent; }
        QPushButton#searchButton {color:@muted; text-align:left; padding:4px 6px; border:1px solid @edge;}
        QFrame#searchPanel {background:@base;border:1px solid @edge;border-radius:12px;}
        QLineEdit#search {background:transparent;border:0px; font-size:15px;}
        QListWidget#hits {border-top:1px solid @edge;border-bottom:1px solid @edge;}
        QFrame#toolbar {background:@bar; border-bottom:1px solid @edge;}
        QFrame#panel {background:@base; border:1px solid @edge; border-radius:11px;}
        QFrame#pathStrip {background:@base; border-bottom:1px solid @edge;}
        QFrame#segment, QFrame#find {background:@chip; border-radius:8px;}
        QFrame#segment QPushButton {border:0; padding:3px 10px; background:transparent; border-radius:7px; font-size:12px;}
        QFrame#segment QPushButton:checked {background:#087bfa;color:white;font-weight:600;}
        QFrame#segment QPushButton:hover:!checked {background:@edge;}
        QFrame#segment QPushButton:disabled {color:@muted;}
        QFrame#scanIssue {background:transparent; border-top:1px solid @edge;}
        QLabel#caption, QLabel#searchStatus {color:@muted; font-size:11px;}
        QLabel#title {font-size:24px; font-weight:700;}
        QLabel#libraryStats {font-size:19px; font-weight:600;}
        QTabBar#libraryReports::tab {background:transparent; color:@muted; padding:7px 12px; border-radius:7px;}
        QTabBar#libraryReports::tab:selected {color:@accent; background:@tint; font-weight:600;}
        QTabBar#libraryReports::tab:hover:!selected {background:@chip;}
        QTreeWidget#libraryRows::item {padding:7px 6px;}
        QTreeWidget#libraryRows::item:hover:!selected {background:@chip;}
        QLabel#size {font-size:26px; font-weight:600;}
        QLabel#heading {font-weight:600;}
        QLabel#muted, QLabel#status {color:@muted; font-size:12px;}
        QLabel#status {border-top:1px solid @edge; padding:5px 10px;}
        QFrame#chip {background:@chip; border-radius:9px;}
        QLabel#chip {font-size:11px; color:@muted; background:@chip; border-radius:8px; padding:2px 1px;}
        QLabel#badge {background:@tint; border-radius:8px;}
        QPushButton {background:@chip; border:1px solid transparent; border-radius:6px; padding:4px 10px;}
        QPushButton:disabled {color:@off;}
        QPushButton:hover {background:@edge;}
        QPushButton:pressed {background:@tint;}
        QPushButton#primary:enabled {background:#0676ee; color:white; font-weight:600;}
        QPushButton#primary:hover {background:#0761cc;}
        QPushButton:focus {border:1px solid @accent;}
        QPushButton::menu-indicator {width:0;}
        QPushButton#plain, QPushButton#up, QPushButton#settings {background:transparent; padding:2px 5px;}
        QPushButton#plain:hover, QPushButton#up:hover, QPushButton#settings:hover {background:@chip;}
        QPushButton#link {background:transparent;color:@accent; padding:1px;}
        QPushButton#danger {background:#cd3e36;color:white;padding:6px 14px;}
        QPushButton[target="true"] {background:@base; border:1px solid @edge; border-radius:12px; padding:0;}
        QPushButton[target="true"]:hover, QPushButton[target="true"]:focus {background:@alt; border-color:@accent;}
        QPushButton[target="true"] QLabel {background:transparent; border:0; padding:0;}
        QTreeView#tree {border-top:1px solid @edge;}
        QLineEdit {border:1px solid @edge; border-radius:6px; background:@chip; padding:4px 6px;}
        QLineEdit:focus {border-color:@accent;}
        QSplitter::handle {background:@edge;}
        QTreeView, QTableView, QListWidget {border:none; outline:none; selection-background-color:@tint; selection-color:@ink; alternate-background-color:@alt;}
        QTreeView#tree::item:selected, QTreeView#tree::branch:selected {background:@tint;}
        QTableView::item {padding:0 7px;}
        QListWidget::item {padding:8px 12px;border-radius:6px;}
        QTableView::item:hover:!selected, QListWidget::item:hover:!selected {background:@chip;}
        QHeaderView, QHeaderView::section {background:@alt; color:@muted; border:none; font-size:12px; font-weight:500;}
        QHeaderView::section {border-right:1px solid @edge; border-bottom:1px solid @edge; padding:6px;}
        QTabBar#views {background:transparent;}
        QTabBar#views::tab {background:transparent; color:@muted; padding:5px 9px; border-radius:12px; margin-right:1px; font-size:12px;}
        QTabBar#views::tab:selected {color:@accent; background:@tint; font-weight:600;}
        QTabBar#views::tab:hover:!selected {background:@chip;}
        QMenu {border:1px solid @edge; padding:5px;}
        QMenu::item {padding:5px 24px 5px 10px;border-radius:4px;}
        QMenu::item:selected {background:#087bfa;color:white;}
        QMenu::item:disabled {color:@off;}
        QMenu::separator {height:1px;background:@edge;margin:4px;}
        QComboBox,QSpinBox {border:1px solid @edge;border-radius:5px;background:@chip;padding:4px 10px;}
        QProgressBar {border:none;background:@track;border-radius:4px;}
        QProgressBar::chunk {background:@accent;border-radius:4px;}
        QToolTip {background:@base; color:@ink; border:1px solid @edge; padding:4px;}
        QScrollBar:vertical {width:11px;background:transparent;}
        QScrollBar:horizontal {height:11px;background:transparent;}
        QScrollBar::handle {background:@off; border-radius:4px; min-height:24px; min-width:24px; margin:1px;}
        QScrollBar::sub-line, QScrollBar::add-line {width:0;height:0;}
    )")
        .replace("@ink", text().name())
        .replace("@accent", accent().name())
        .replace("@muted", muted().name())
        .replace("@track", track().name())
        .replace("@base", dark ? "#212226" : "#ffffff")
        .replace("@edge", dark ? "#43444a" : "#e4e5e8")
        .replace("@bar", dark ? "#28292e" : "#fcfcfd")
        .replace("@chip", dark ? "#393b42" : "#eff0f2")
        .replace("@alt", dark ? "#292a2e" : "#f7f8fa")
        .replace("@tint", dark ? "#304d72" : "#dbeaff")
        .replace("@off", dark ? "#6c6e76" : "#bcbec4")
        .replace("@warning", dark ? "#493824" : "#fff5e9");
}
