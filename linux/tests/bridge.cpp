// Loopback-only test harness. Secrets never go into argv or diagnostic output.
#include "coset_features.h"
#include <QCoreApplication>
#include <QJsonDocument>
#include <iostream>
#ifndef Q_OS_WIN
#include <sys/stat.h>
#endif
int main(int argc, char **argv) {
#ifndef Q_OS_WIN
    umask(0077);
#endif
    QCoreApplication app(argc, argv);
    if (!qEnvironmentVariableIsSet("COSET_TEST_PORT"))
        return 2;
    std::string input;
    while (std::getline(std::cin, input)) {
        auto result = Features::call(QJsonDocument::fromJson(QByteArray::fromStdString(input)).object());
        std::cout << QJsonDocument(result).toJson(QJsonDocument::Compact).constData() << std::endl;
    }
}
