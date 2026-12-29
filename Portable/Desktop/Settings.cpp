#include "Window.h"

void Window::preferences() {
    QDialog dialog(this);
    dialog.setWindowTitle("DiskLens Settings");
    dialog.setMinimumSize(560, 420);
    QVBoxLayout layout(&dialog);
    auto *pages = new QTabWidget;
    layout.addWidget(pages);
    auto page = [&](QString title) {
        auto *area = new QWidget;
        auto *form = new QFormLayout(area);
        form->setContentsMargins(18, 16, 18, 16);
        form->setVerticalSpacing(12);
        pages->addTab(area, title);
        return form;
    };
    auto combo = [](QFormLayout *form, QString label, QStringList items, int index) {
        auto *c = new QComboBox;
        c->addItems(items);
        c->setCurrentIndex(index);
        form->addRow(label, c);
        return c;
    };
    auto number = [](QFormLayout *form, QString label, int value, int min, int max, QString suffix = "") {
        auto *box = new QSpinBox;
        box->setRange(min, max);
        box->setValue(value);
        box->setSuffix(suffix);
        form->addRow(label, box);
        return box;
    };
    auto check = [](QFormLayout *form, QString label, bool checked) {
        auto *c = new QCheckBox(label);
        c->setChecked(checked);
        form->addRow(c);
        return c;
    };
    auto *general = page("Sizes");
    auto *mode = combo(general, "Show", {"On Disk", "Size", "Files", "% of Parent"}, pref.mode);
    auto *unitChoice = combo(general, "Unit", {"Auto", "B", "KB", "MB", "GB", "TB", "PB"}, pref.unit);
    auto *appearance = combo(general, "Appearance", {"System", "Light", "Dark"}, pref.appearance);
    auto *base = combo(general, "Units", {"Decimal (KB, MB, GB)", "Binary (KiB, MiB, GiB)"}, pref.binary);
    auto *places = number(general, "Decimal places", pref.decimals, 0, 3);
    auto *example = new QLabel;
    example->setObjectName("muted");
    general->addRow("Example", example);
    auto refresh = [&] {
        QSignalBlocker block(unitChoice);
        Prefs p = pref;
        p.binary = base->currentIndex() == 1;
        p.decimals = places->value();
        p.unit = unitChoice->currentIndex();
        const QStringList iec{"Auto", "B", "KiB", "MiB", "GiB", "TiB", "PiB"};
        for (int i = 2; i < iec.size(); ++i)
            unitChoice->setItemText(i, p.binary ? iec[i] : QString(iec[i]).remove('i'));
        example->setText(p.bytes(1234567890));
    };
    connect(unitChoice, &QComboBox::currentIndexChanged, &dialog, refresh);
    connect(base, &QComboBox::currentIndexChanged, &dialog, refresh);
    connect(places, &QSpinBox::valueChanged, &dialog, refresh);
    refresh();
    auto *clear = new QPushButton("Clear Scan History…");
    general->addRow(clear);
    connect(clear, &QPushButton::clicked, this, &Window::forget);
    auto *folders = page("Tree");
    auto *bars = check(folders, "Show size bars", pref.bars);
    auto *scale = combo(folders, "Scale bars to", {"Whole scan", "Parent folder"}, pref.parentScale);
    auto startColor = pref.barStart, endColor = pref.barEnd;
    auto *colorsRow = new QHBoxLayout;
    auto *left = new QPushButton("Left"), *right = new QPushButton("Right"),
         *reset = new QPushButton("Reset bar colors");
    colorsRow->addWidget(left);
    colorsRow->addWidget(right);
    colorsRow->addWidget(reset);
    folders->addRow("Bar color", colorsRow);
    auto paint = [&] {
        for (auto *b : {left, right}) {
            QPixmap sample(28, 14);
            sample.fill(b == left ? startColor : endColor);
            b->setIcon(QIcon(sample));
            b->setIconSize(sample.size());
        }
    };
    for (auto *b : {left, right})
        connect(b, &QPushButton::clicked, &dialog, [&, b] {
            auto &color = b == left ? startColor : endColor;
            auto chosen = QColorDialog::getColor(color, &dialog, "Bar color", QColorDialog::ShowAlphaChannel);
            if (chosen.isValid()) {
                color = chosen;
                paint();
            }
        });
    connect(reset, &QPushButton::clicked, &dialog, [&] {
        startColor = QColor("#7dbbff");
        endColor = QColor("#3478f6");
        paint();
    });
    paint();
    auto *bold = number(folders, "Bold above", pref.bold, 0, 100, " %");
    bold->setSpecialValueText("Never");
    auto *small = number(folders, "Hide folders smaller than", pref.hideMB, 0, 1000000, " MB");
    small->setSpecialValueText("Show everything");
    auto *hidden = check(folders, "Show hidden files and folders", pref.hidden);
    auto *loose = check(folders, "Show a [Files] entry for loose files", pref.loose);
    auto *byName = check(folders, "Sort by name instead of size", pref.byName);
    auto *visual = page("Treemap");
    auto *depth = number(visual, "Levels shown", pref.depth, 1, 12);
    auto *minTile = number(visual, "Smallest tile", pref.minTile, 2, 40, " px");
    auto *cushion = check(visual, "Cushion shading", pref.cushion);
    auto *colors = combo(visual, "Colors", {"By top-level folder", "By depth"}, pref.byDepth);
    auto *scans = page("Scanning");
    auto *startup = combo(scans, "On launch",
                          {"Automatic (Scanner when empty, Library once saved)", "Library", "Scanner"},
                          pref.startupView);
    auto *limit = number(scans, "Largest files to list", pref.limit, 10, 2000);
    limit->setSingleStep(10);
#ifdef Q_OS_WIN
    auto *cloud = combo(scans, "Cloud-only folders", {"Read after local files", "Skip until Read Now"},
                        pref.readCloud ? 0 : 1);
    auto *notice = new QLabel("Reading a folder may contact its sync provider. DiskLens requests directory "
                              "listings, never file contents.");
    notice->setWordWrap(true);
    scans->addRow(notice);
#endif
    auto *info = new QLabel("Changes apply to the next scan. On Disk reports allocated space, which can "
                            "differ from logical size for sparse or compressed files. Hard links count once. "
                            "Scans stay on one volume and never follow symbolic links or junctions.");
    info->setWordWrap(true);
    scans->addRow(info);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    layout.addWidget(buttons);
    if (dialog.exec() != QDialog::Accepted) return;
    pref.mode = mode->currentIndex();
    pref.unit = unitChoice->currentIndex();
    pref.barStart = startColor;
    pref.barEnd = endColor;
#ifdef Q_OS_WIN
    pref.readCloud = cloud->currentIndex() == 0;
#endif
    pref.appearance = appearance->currentIndex();
    pref.startupView = startup->currentIndex();
    pref.binary = base->currentIndex();
    pref.decimals = places->value();
    pref.bars = bars->isChecked();
    pref.parentScale = scale->currentIndex();
    pref.bold = bold->value();
    pref.hideMB = small->value();
    pref.hidden = hidden->isChecked();
    pref.loose = loose->isChecked();
    pref.byName = byName->isChecked();
    pref.depth = depth->value();
    pref.minTile = minTile->value();
    pref.cushion = cushion->isChecked();
    pref.byDepth = colors->currentIndex();
    pref.limit = limit->value();
    changeSettings();
}
