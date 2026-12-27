#pragma once
#include <QPrinterInfo>

class QPdfDocument;
class QPrinter;
class QWidget;

enum class PrintDestination { Printer, Export, Cancel };
PrintDestination printDestination(QWidget *owner,
                                  const QStringList &printers = QPrinterInfo::availablePrinterNames());

// Render a previously chosen range to a printer configured by the native dialog.
bool printPages(QPdfDocument &pdf, QPrinter &printer);
