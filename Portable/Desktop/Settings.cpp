#include "Window.h"

void Window::preferences() {
    QDialog dialog(this);
    dialog.setWindowTitle("DiskLens Settings");
    dialog.setMinimumWidth(460);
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
    auto *general = page("General");
    auto *appearance = combo(general, "Appearance", {"System", "Light", "Dark"}, pref.appearance);
    auto *base = combo(general, "Units", {"Decimal (KB, MB, GB)", "Binary (KiB, MiB, GiB)"}, pref.binary);
    auto *places = number(general, "Decimal places", pref.decimals, 0, 3);
    auto *clear = new QPushButton("Clear Scan History…");
    general->addRow(clear);
    connect(clear, &QPushButton::clicked, this, &Window::forget);
    auto *folders = page("Folder Tree");
    auto *bars = check(folders, "Show size bars", pref.bars);
    auto *scale = combo(folders, "Scale bars to", {"Whole scan", "Parent folder"}, pref.parentScale);
    auto *bold = number(folders, "Bold above", pref.bold, 0, 100, " %");
    auto *small = number(folders, "Hide folders smaller than", pref.hideMB, 0, 1000000, " MB");
    auto *hidden = check(folders, "Show hidden files and folders", pref.hidden);
    auto *loose = check(folders, "Show a [Files] entry for loose files", pref.loose);
    auto *byName = check(folders, "Sort by name instead of size", pref.byName);
    auto *visual = page("Treemap");
    auto *depth = number(visual, "Levels shown", pref.depth, 1, 12);
    auto *minTile = number(visual, "Smallest tile", pref.minTile, 2, 40, " px");
    auto *cushion = check(visual, "Cushion shading", pref.cushion);
    auto *colors = combo(visual, "Colors", {"By top-level folder", "By depth"}, pref.byDepth);
    auto *scans = page("Scanning");
    auto *limit = number(scans, "Largest files to list", pref.limit, 10, 2000);
    limit->setSingleStep(10);
    auto *info = new QLabel("Changes apply to the next scan. DiskLens counts hard links once and stays on "
                            "one volume. Offline entries and Windows reparse points are skipped.");
    info->setWordWrap(true);
    scans->addRow(info);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    layout.addWidget(buttons);
    if (dialog.exec() != QDialog::Accepted) return;
    pref.appearance = appearance->currentIndex();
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
