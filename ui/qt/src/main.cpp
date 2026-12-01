// SPDX-License-Identifier: GPL-3.0-or-later
#include "MainWindow.h"
#include "SteerClient.h"

#include <QApplication>
#include <QCommandLineParser>

int main(int argc, char* argv[]) {
    QApplication app(argc, argv);
    QApplication::setApplicationName(QStringLiteral("steer-qt"));

    QCommandLineParser parser;
    parser.addHelpOption();
    QCommandLineOption socketOpt(
        {QStringLiteral("s"), QStringLiteral("socket")},
        QStringLiteral("steerd Unix socket path"),
        QStringLiteral("path"),
        QStringLiteral("/run/steer/steer.sock"));
    parser.addOption(socketOpt);
    parser.process(app);

    SteerClient client(parser.value(socketOpt));
    MainWindow window(&client);
    window.show();
    return app.exec();
}
