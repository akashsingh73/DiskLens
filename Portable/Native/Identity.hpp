#pragma once
#include "CDiskLens.h"
#include <QString>

// Same lossless decimal representation as FileKey.label in DiskScan.swift.
// The Qt desktop rechecks this identity before any file operation.
inline QString identity(const DLInfo &info) {
    return QString("%1-%2-%3-%4")
        .arg(qulonglong(info.device))
        .arg(qulonglong(info.file_high))
        .arg(qulonglong(info.file_low))
        .arg(qulonglong(info.created));
}
