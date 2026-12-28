#include "Window.h"
#include <QApplication>
#include <QStyleFactory>

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    app.setOrganizationName("DiskLens");
    app.setApplicationName("DiskLens");
    app.setStyle(QStyleFactory::create("Fusion"));
    Window window;
    window.show();
    const auto args = app.arguments();
    if (args.size() == 2) window.scan(args[1]);
    return app.exec();
}
