#pragma once
#include <QStringList>
#include <algorithm>

// Use the same query for the immediate folder results and the file pass.
class SearchTerms {
    QStringList words;
    static QString fold(QString text) {
        text = text.normalized(QString::NormalizationForm_KD).toCaseFolded();
        text.removeIf([](QChar c) { return c.category() == QChar::Mark_NonSpacing; });
        return text.normalized(QString::NormalizationForm_C);
    }

  public:
    explicit SearchTerms(const QString &query)
        : words(fold(query).simplified().split(' ', Qt::SkipEmptyParts)) {}
    bool isEmpty() const { return words.isEmpty(); }
    bool matches(const QString &text) const {
        const auto name = fold(text);
        return !isEmpty() && std::all_of(words.begin(), words.end(),
                                         [&](const QString &word) { return name.contains(word); });
    }
};
