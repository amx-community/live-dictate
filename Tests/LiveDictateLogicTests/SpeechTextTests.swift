import Foundation
import Testing
@testable import LiveDictateLogic

/// "Read aloud": the text cut into synthesis requests (SentenceSplitter).
@Suite struct SentenceSplitterTests {
    static func texts(_ s: String, maxLength: Int = SentenceSplitter.defaultMaxLength) -> [String] {
        SentenceSplitter.split(s, maxLength: maxLength).map(\.text)
    }

    @Test func splitsAtSentenceMarks() {
        #expect(Self.texts("Привет. Как дела? Отлично! Ну… посмотрим.")
            == ["Привет.", "Как дела?", "Отлично!", "Ну… посмотрим."])
        #expect(Self.texts("Что?! Правда... Да.") == ["Что?!", "Правда...", "Да."])
        #expect(Self.texts("Готово… Дальше.") == ["Готово…", "Дальше."])
    }

    @Test func aLowercaseWordAfterTheMarkContinuesTheSentence() {
        #expect(Self.texts("— Куда? — спросил он. — Домой.") == ["— Куда? — спросил он.", "— Домой."])
        #expect(Self.texts("«Стой!» — крикнул он. Все замерли.") == ["«Стой!» — крикнул он.", "Все замерли."])
        #expect(Self.texts("Ну... ладно, пойдём.") == ["Ну... ладно, пойдём."])
    }

    @Test func closingQuotesAndBracketsStayWithTheSentence() {
        #expect(Self.texts("Он сказал: «Да.» Потом ушёл.") == ["Он сказал: «Да.»", "Потом ушёл."])
        #expect(Self.texts("(Это важно.) Запомни.") == ["(Это важно.)", "Запомни."])
    }

    @Test func numbersAndDotsInsideWordsDoNotSplit() {
        #expect(Self.texts("Версия 3.5 вышла. Сайт example.com работает.")
            == ["Версия 3.5 вышла.", "Сайт example.com работает."])
        #expect(Self.texts("Цена 1.299,50 руб. за штуку.") == ["Цена 1.299,50 руб. за штуку."])
    }

    @Test func abbreviations() {
        #expect(Self.texts("Это, т.е. главное, ясно. Дальше.") == ["Это, т.е. главное, ясно.", "Дальше."])
        #expect(Self.texts("Это, т. е. главное, ясно.") == ["Это, т. е. главное, ясно."])
        #expect(Self.texts("Яблоки, груши и т. д. Потом овощи.") == ["Яблоки, груши и т. д.", "Потом овощи."])
        #expect(Self.texts("Яблоки, груши и т.п. Потом овощи.") == ["Яблоки, груши и т.п.", "Потом овощи."])
        #expect(Self.texts("Это было в 1999 г. Потом всё изменилось.") == ["Это было в 1999 г.", "Потом всё изменилось."])
        #expect(Self.texts("Он живёт в г. Москва на ул. Ленина.") == ["Он живёт в г. Москва на ул. Ленина."])
        #expect(Self.texts("Автор — А. С. Пушкин. Год — 1830.") == ["Автор — А. С. Пушкин.", "Год — 1830."])
        #expect(Self.texts("См. рис. 5 и стр. 12. Там всё.") == ["См. рис. 5 и стр. 12.", "Там всё."])
        #expect(Self.texts("Проф. Иванов пришёл. Mr. Smith тоже.") == ["Проф. Иванов пришёл.", "Mr. Smith тоже."])
        #expect(Self.texts("Стоит 5 руб. Дорого.") == ["Стоит 5 руб.", "Дорого."])
        #expect(Self.texts("В XIX в. жили иначе.") == ["В XIX в. жили иначе."])
        #expect(Self.texts("Это было в XIX в. Тогда жили иначе.") == ["Это было в XIX в.", "Тогда жили иначе."])
        #expect(Self.texts("В XIX–XX вв. Потом всё изменилось.") == ["В XIX–XX вв.", "Потом всё изменилось."])
        #expect(Self.texts("Это было в ХІХ в. Тогда жили иначе.") == ["Это было в ХІХ в.", "Тогда жили иначе."], "Cyrillic look-alikes")
        #expect(Self.texts("Слово mid в. Москва.") == ["Слово mid в. Москва."], "not a numeral")
        #expect(Self.texts("С г. Москвой нас связывает многое.") == ["С г. Москвой нас связывает многое."],
                "a lone Cyrillic С is a word")
        #expect(Self.texts("В 1990–2000 гг. Тогда было иначе.") == ["В 1990–2000 гг.", "Тогда было иначе."])
    }

    @Test func listNumbersStayWithTheirItem() {
        #expect(Self.texts("1. Купить хлеб.\n2. Позвонить.") == ["1. Купить хлеб.", "2. Позвонить."])
        #expect(Self.texts("Это было в 2020. Потом.") == ["Это было в 2020.", "Потом."])
    }

    @Test func linesAndParagraphs() {
        let pieces = SentenceSplitter.split("Глава 1\nНачало. Второе.\n\nНовый абзац.\r\nСтрока")
        #expect(pieces.map(\.text) == ["Глава 1", "Начало.", "Второе.", "Новый абзац.", "Строка"])
        #expect(pieces.map(\.pause) == [.sentence, .sentence, .paragraph, .sentence, .none])
        #expect(pieces.map(\.pause.milliseconds) == [500, 500, 900, 500, 0])
        // Hard-wrapped lines are joined; a hyphenated word is joined back.
        #expect(Self.texts("Это длинное предложение,\nкоторое перенесено на\nновую строку. Конец.")
            == ["Это длинное предложение, которое перенесено на новую строку.", "Конец."])
        // A line-end hyphen keeps the hyphen (a real one must survive): «по-русски».
        #expect(Self.texts("Говорим по-\nрусски.") == ["Говорим по-русски."])
        #expect(Self.texts("Это приме-\nчание.") == ["Это приме-чание."])
        // A heading, a blank line, then a line starting lowercase: still two pieces.
        #expect(SentenceSplitter.split("Введение\n\nи вот текст.").map(\.text) == ["Введение", "и вот текст."])
        // Several blank lines (with spaces) are one paragraph break; U+2029 is one too.
        #expect(SentenceSplitter.split("Один.\n  \n\n\nДва.\u{2029}Три.").map(\.pause) == [.paragraph, .paragraph, .none])
    }

    @Test func whitespaceIsCollapsedAndEmptyPiecesDropped() {
        #expect(Self.texts("  Раз,\t\tдва   три.  \n\n***\n\n — \n\nЧетыре.  ") == ["Раз, два три.", "Четыре."])
        #expect(SentenceSplitter.split("").isEmpty)
        #expect(SentenceSplitter.split(" \n\n … ... ").isEmpty)
        // A dropped piece hands its (longer) pause to the one before.
        let p = SentenceSplitter.split("Раз. ...\n\nДва.")
        #expect(p.map(\.text) == ["Раз.", "Два."])
        #expect(p.map(\.pause) == [.paragraph, .none])
        #expect(Self.texts("Счёт 3:2.") == ["Счёт 3:2."])
        #expect(Self.texts("42") == ["42"])
    }

    @Test func aLongSentenceIsCutAtClausesThenSpacesUnderTheCap() {
        let clause = String(repeating: "слово ", count: 6).trimmingCharacters(in: .whitespaces)  // 35 chars
        let sentence = (0..<6).map { _ in clause }.joined(separator: ", ") + "."
        let pieces = SentenceSplitter.split(sentence, maxLength: 80)
        #expect(pieces.count > 1)
        for p in pieces { #expect(p.text.count <= 80, "\(p.text.count): \(p.text)") }
        #expect(pieces.dropLast().allSatisfy { $0.text.hasSuffix(",") && $0.pause == .clause })
        #expect(pieces.map(\.text).joined(separator: " ") == sentence)

        let noCommas = String(repeating: "слово ", count: 40).trimmingCharacters(in: .whitespaces) + "."
        let cut = SentenceSplitter.split(noCommas, maxLength: 50)
        for p in cut { #expect(p.text.count <= 50) }
        #expect(cut.dropLast().allSatisfy { $0.pause == SpeechPiece.Pause.none })
        #expect(cut.map(\.text).joined(separator: " ") == noCommas)

        let oneWord = String(repeating: "а", count: 120)
        let hard = SentenceSplitter.split(oneWord, maxLength: 50)
        #expect(hard.map(\.text.count) == [50, 50, 20])
    }

    /// A large text with no sentence marks (one huge sentence, one huge line) and a
    /// large hard-wrapped paragraph: linear, not quadratic.
    @Test func largeUnpunctuatedTextIsSplitFast() {
        let words = String(repeating: "слово ", count: 50_000)  // 300 000 characters, no marks, no lines
        var started = Date()
        let pieces = SentenceSplitter.split(words)
        let flat = Date().timeIntervalSince(started)
        #expect(pieces.count >= 1_000 && pieces.allSatisfy { $0.text.count <= SentenceSplitter.defaultMaxLength })
        #expect(flat < 1, "\(flat) s for 300 000 characters (a debug build)")

        let wrapped = String(repeating: "много слов на строке без точки\n", count: 10_000)  // one paragraph
        started = Date()
        let lines = SentenceSplitter.split(wrapped)
        let joined = Date().timeIntervalSince(started)
        #expect(lines.count >= 1_000)
        #expect(joined < 1, "\(joined) s for 10 000 wrapped lines (a debug build)")
    }

    @Test func yearsAndCenturies() {
        for t in ["1999", "1990–2000", "XIX", "XIX-XX", "MMXX", "IV", "ХІХ", "ХХ", "X", "C"] {
            #expect(SentenceSplitter.isYearOrCentury(t), "\(t)")
        }
        for t in ["", "мы", "в", "19a", "—", "xix", "MID", "CIVIL", "IIII", "VV", "Мы", "С", "М", "Х"] {
            #expect(!SentenceSplitter.isYearOrCentury(t), "\(t)")
        }
    }

    @Test func pluralForms() {
        let ru = [0: PluralForm.many, 1: .one, 2: .few, 4: .few, 5: .many, 11: .many, 12: .many, 14: .many, 21: .one,
                  22: .few, 25: .many, 101: .one, 111: .many, 112: .many, 122: .few]
        for (n, form) in ru { #expect(PluralForm.of(n, language: "ru") == form, "ru \(n)") }
        #expect(PluralForm.of(1, language: "en") == .one)
        for n in [0, 2, 5, 21] { #expect(PluralForm.of(n, language: "en") == .many, "en \(n)") }
    }

    @Test func pauseSamples() {
        #expect(SpeechPiece("а", pause: .sentence).pauseSamples(sampleRate: 24_000) == 12_000)
        #expect(SpeechPiece("а", pause: .none).pauseSamples(sampleRate: 24_000) == 0)
    }
}

/// The speech model in the catalog: a GGUF with two dictionaries counted as part of it.
@Suite struct SpeechModelCatalogTests {
    @Test func theSpeechModelCarriesItsDictionaries() {
        let m = ModelCatalog.speech
        #expect(ModelCatalog.downloadable.last == m)
        #expect(!ModelCatalog.all.contains(m), "not a recognition model")
        #expect(ModelCatalog.model(id: m.id) == nil)
        #expect(ModelCatalog.downloadableModel(id: m.id) == m)
        #expect(m.files.map(\.fileName) == ["gigaedge-tts-f16.gguf", "gigaedge-tts-text-ru/yo.dict",
                                            "gigaedge-tts-text-ru/morph.dict"])
        #expect(m.totalSize == 207_949_472 + 732_419 + 3_473_259)
        #expect(m.megabytes == 212)
        for f in m.files {
            #expect(f.url.absoluteString.contains("/resolve/"), "pinned to a revision")
            #expect(!f.url.absoluteString.contains("/main/"))
            #expect(f.expectedSHA256.count == 64)
        }
        #expect(ModelCatalog.small.files == [ModelCatalog.small])
        #expect(ModelCatalog.small.megabytes == 271)
    }

    @Test func deletingTheSpeechModel() {
        let m = ModelCatalog.speech
        let plan = ModelCatalog.deletion(of: m, selectedID: nil, speakersOn: true, dictating: true,
                                         downloadingID: nil, retranscribingID: nil)
        #expect(plan == .init(releasesSynthesizer: true), "dictation and Speakers are not affected")
        #expect(ModelCatalog.deletion(of: m, selectedID: nil, speakersOn: false, dictating: false,
                                      downloadingID: nil, retranscribingID: nil, speaking: true).blocked == .speaking)
        #expect(ModelCatalog.deletion(of: m, selectedID: nil, speakersOn: false, dictating: false,
                                      downloadingID: m.id, retranscribingID: nil).blocked == .downloading)
        // Speaking blocks only the speech model.
        #expect(ModelCatalog.deletion(of: ModelCatalog.large, selectedID: ModelCatalog.small.id, speakersOn: false,
                                      dictating: false, downloadingID: nil, retranscribingID: nil,
                                      speaking: true).blocked == nil)
    }
}
