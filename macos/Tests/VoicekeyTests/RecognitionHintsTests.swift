//
//  RecognitionHintsTests.swift
//  辞書の言葉を認識エンジンへ単語リストとして渡す機能の単体テスト
//
//  - 辞書からどの言葉を選ぶか（有効な行の変換先だけ・重複なし・文やアドレスは渡さない）
//  - エンジンごとの送り方（Soniox=context.terms / OpenAI=keywords[] / Groq=prompt の後ろ）
//  - 上限（Groq の prompt は 896 バイトを超えると認識ごと失敗するので、絶対に超えない）
//  - スイッチの既定はオフ（Soniox と OpenAI は料金が増えるので、オンにするのは本人）
//
//  すべてオフライン（リクエストを組み立てて中身を見るだけ・通信しない）。
//

import XCTest
@testable import voicekey

final class RecognitionHintsTests: XCTestCase {

    private func rule(_ from: String, _ to: String, enabled: Bool = true) -> ReplacementRule {
        ReplacementRule(id: UUID(), from: from, to: to, enabled: enabled)
    }

    private let dummyAudio = Transcriber.EncodedAudio(
        data: Data([0x52, 0x49, 0x46, 0x46]), filename: "audio.wav", contentType: "audio/wav"
    )

    private func has(_ request: URLRequest, _ string: String) -> Bool {
        (request.httpBody ?? Data()).range(of: Data(string.utf8)) != nil
    }

    private func field(_ name: String, _ value: String) -> String {
        "name=\"\(name)\"\r\n\r\n\(value)\r\n"
    }

    // MARK: - 言葉の選び方

    func testTermsUseEnabledTargetsInOrderWithoutDuplicates() {
        let rules = [
            rule("ボイスキー", " voicekey "),
            rule("グロック", "Groq"),
            rule("ぐろっく", "Groq"),              // 同じ変換先は 1 回だけ
            rule("キャディ", "Caddy", enabled: false), // 無効な行は使わない
            rule("", "Soniox"),                    // 変換元が空の行は置き換えにも使われない
        ]
        XCTAssertEqual(RecognitionHints.terms(from: rules), ["voicekey", "Groq"])
    }

    func testTermsSkipUnsuitableTargets() {
        let rules = [
            rule("えーと", ""),                         // その語を消す行
            rule("いち", "1"),                          // 数字だけ
            rule("やじるし", "→"),                      // 記号だけ
            rule("めーる", "someone@example.com"),      // アドレス
            rule("さいと", "https://example.com"),
            rule("たぐ", "<b>"),                        // OpenAI が要求ごと拒否する文字
            rule("かいぎょう", "a\nb"),
            rule("たぶ", "a\tb"),                      // 制御文字
            rule("ながい", String(repeating: "あ", count: RecognitionHints.maxTermLength + 1)),
            rule("おーけー", "AC-42"),                  // 文字を含めば数字・記号まじりでも渡す
        ]
        XCTAssertEqual(RecognitionHints.terms(from: rules), ["AC-42"])
    }

    func testSupportsOnlyEnginesThatAcceptTerms() {
        XCTAssertTrue(RecognitionHints.supports(.soniox))
        XCTAssertTrue(RecognitionHints.supports(.openai))
        XCTAssertTrue(RecognitionHints.supports(.groq))
        XCTAssertFalse(RecognitionHints.supports(.openaiLive))
        XCTAssertFalse(RecognitionHints.supports(.elevenlabs))
        XCTAssertFalse(RecognitionHints.supports(.azureMAI))
        XCTAssertFalse(RecognitionHints.supports(.appleLocal))
    }

    // MARK: - Groq（Whisper の prompt）

    func testWhisperPromptAppendsTermsAfterUserPrompt() {
        XCTAssertEqual(
            Transcriber.whisperPrompt(userPrompt: "会議の話", terms: ["voicekey", "Groq"]),
            Transcriber.numeralStyleHint + " 会議の話 voicekey、Groq"
        )
        // 言葉が無ければ今までと同じ文
        XCTAssertEqual(Transcriber.whisperPrompt(userPrompt: "", terms: []), Transcriber.numeralStyleHint)
    }

    /// 言葉が多くても 896 バイトを超えない（超えると Groq が HTTP 400 を返し、認識ごと失敗する）
    func testWhisperPromptNeverExceedsGroqLimit() throws {
        let terms = (0..<200).map { "用語その\($0)" }
        let prompt = Transcriber.whisperPrompt(userPrompt: "", terms: terms)
        XCTAssertLessThanOrEqual(prompt.utf8.count, RecognitionHints.groqPromptByteLimit)
        XCTAssertTrue(prompt.hasPrefix(Transcriber.numeralStyleHint + " 用語その0、用語その1"))
        // 途中で切れた言葉を入れない（最後の言葉も丸ごと入っている）
        let last = try XCTUnwrap(prompt.components(separatedBy: "、").last)
        XCTAssertTrue(terms.contains(last))
    }

    /// 利用者のプロンプトだけで上限を超えるときは、文字の切れ目で後ろを切る（言葉は足さない）
    func testWhisperPromptTruncatesOverlongUserPrompt() {
        let long = String(repeating: "あ", count: 400) // 1200 バイト
        let prompt = Transcriber.whisperPrompt(userPrompt: long, terms: ["voicekey"])
        XCTAssertLessThanOrEqual(prompt.utf8.count, RecognitionHints.groqPromptByteLimit)
        XCTAssertFalse(prompt.contains("voicekey"))
        XCTAssertTrue(prompt.hasSuffix("あ")) // 文字の途中で切れていない
    }

    /// Groq 以外の Whisper 形式（旧 OpenAI Whisper 系）には言葉を足さず、長いプロンプトも切らない（今までどおり）
    func testNonGroqWhisperPromptIsUntouched() {
        let long = String(repeating: "あ", count: 400)
        XCTAssertEqual(
            Transcriber.whisperPrompt(userPrompt: long, terms: ["voicekey"], forGroq: false),
            Transcriber.numeralStyleHint + " " + long
        )
        let t = Transcriber(backend: .openai, model: "whisper-1", language: "ja", prompt: "", terms: ["voicekey"])
        let request = t.openAIRequest(audio: dummyAudio, apiKey: "test-key", gptTranscribeFormat: t.usesGptTranscribeFormat)
        // prompt の欄は今までと同じ文だけ（区切り文字列にアプリ名が入るので、欄の中身で確かめる）
        XCTAssertTrue(has(request, field("prompt", Transcriber.numeralStyleHint)))
        XCTAssertFalse(has(request, "keywords[]"))
    }

    func testGroqRequestCarriesTermsInPrompt() {
        let t = Transcriber(
            backend: .groq, model: "whisper-large-v3-turbo", language: "ja", prompt: "", terms: ["voicekey", "Groq"])
        let request = t.openAIRequest(audio: dummyAudio, apiKey: "test-key", gptTranscribeFormat: t.usesGptTranscribeFormat)
        XCTAssertTrue(has(request, field("prompt", Transcriber.numeralStyleHint + " voicekey、Groq")))
        XCTAssertFalse(has(request, "keywords[]"))
    }

    // MARK: - OpenAI（gpt-transcribe の keywords[]）

    func testGptTranscribeSendsKeywordsOneByOne() {
        let t = Transcriber(
            backend: .openai, model: "gpt-transcribe", language: "ja", prompt: "会議の話", terms: ["voicekey", "Groq"])
        let request = t.openAIRequest(audio: dummyAudio, apiKey: "test-key", gptTranscribeFormat: t.usesGptTranscribeFormat)
        XCTAssertTrue(has(request, field("keywords[]", "voicekey")))
        XCTAssertTrue(has(request, field("keywords[]", "Groq")))
        // 利用者のプロンプトはそのまま（言葉を混ぜない）
        XCTAssertTrue(has(request, field("prompt", "会議の話")))
    }

    /// 言葉が無ければ今までと同じ形（keywords[] を付けない）
    func testGptTranscribeWithoutTermsSendsNoKeywords() {
        let t = Transcriber(backend: .openai, model: "gpt-transcribe", language: "ja", prompt: "")
        let request = t.openAIRequest(audio: dummyAudio, apiKey: "test-key", gptTranscribeFormat: t.usesGptTranscribeFormat)
        XCTAssertFalse(has(request, "keywords[]"))
    }

    func testOpenAIKeywordsStayWithinBudget() {
        let terms = (0..<500).map { "用語その\($0)" }
        let fitted = RecognitionHints.openAIKeywords(terms)
        XCTAssertLessThanOrEqual(fitted.reduce(0) { $0 + $1.utf8.count }, RecognitionHints.openAIKeywordByteLimit)
        XCTAssertEqual(Array(terms.prefix(fitted.count)), fitted)
        XCTAssertFalse(fitted.isEmpty)
    }

    /// 1 文字の語が大量にあっても、件数が膨らまない（1 語ごとに区切りや欄の分を上乗せして数える）
    func testShortTermsDoNotInflateCount() {
        let terms = Array(repeating: "A", count: 10_000)
        let perTerm = 1 + RecognitionHints.perTermOverheadBytes
        XCTAssertLessThanOrEqual(
            RecognitionHints.openAIKeywords(terms).count, RecognitionHints.openAIKeywordByteLimit / perTerm + 1)
        XCTAssertLessThanOrEqual(
            RecognitionHints.sonioxTerms(terms, prompt: "").count, RecognitionHints.sonioxContextByteLimit / perTerm + 1)
    }

    // MARK: - Soniox（context.terms）

    private func context(_ json: String) throws -> [String: Any]? {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return object["context"] as? [String: Any]
    }

    func testSonioxConfigCarriesTermsBesidePrompt() throws {
        let ctx = try context(SonioxLiveTranscriber.configJSON(
            apiKey: "test-key", model: "stt-rt-v5", language: "ja", prompt: "会議の話", terms: ["voicekey", "Groq"]))
        XCTAssertEqual(ctx?["text"] as? String, "会議の話")
        XCTAssertEqual(ctx?["terms"] as? [String], ["voicekey", "Groq"])
    }

    func testSonioxConfigWithOnlyTerms() throws {
        let ctx = try context(SonioxLiveTranscriber.configJSON(
            apiKey: "test-key", model: "stt-rt-v5", language: "ja", prompt: "", terms: ["voicekey"]))
        XCTAssertNil(ctx?["text"])
        XCTAssertEqual(ctx?["terms"] as? [String], ["voicekey"])
    }

    /// 言葉もプロンプトも無ければ context ごと送らない（今までと同じ）
    func testSonioxConfigWithoutTermsHasNoContext() throws {
        XCTAssertNil(try context(SonioxLiveTranscriber.configJSON(
            apiKey: "test-key", model: "stt-rt-v5", language: "ja", prompt: "", terms: [])))
    }

    /// context の上限（超えると認識ごと失敗する）に収まる分だけ渡す
    func testSonioxTermsStayWithinContextBudget() {
        let terms = (0..<2000).map { "用語その\($0)" }
        let prompt = String(repeating: "あ", count: 1000) // 3000 バイト
        let fitted = RecognitionHints.sonioxTerms(terms, prompt: prompt)
        let total = prompt.utf8.count + fitted.reduce(0) { $0 + $1.utf8.count }
        XCTAssertLessThanOrEqual(total, RecognitionHints.sonioxContextByteLimit)
        XCTAssertFalse(fitted.isEmpty)
        // プロンプトだけで上限を超えるなら、言葉は 1 つも足さない
        XCTAssertTrue(RecognitionHints.sonioxTerms(terms, prompt: String(repeating: "あ", count: 3000)).isEmpty)
    }

    // MARK: - 認識器の作り直し・設定

    /// 言葉が変わったら作り直す（同じなら接続を使い回す）
    func testHasSameConfigComparesTerms() {
        let t = Transcriber(backend: .groq, model: "m", language: "ja", prompt: "", terms: ["voicekey"])
        XCTAssertTrue(t.hasSameConfig(backend: .groq, model: "m", language: "ja", prompt: "", terms: ["voicekey"]))
        XCTAssertFalse(t.hasSameConfig(backend: .groq, model: "m", language: "ja", prompt: "", terms: []))
        XCTAssertFalse(t.hasSameConfig(backend: .groq, model: "m", language: "ja", prompt: "", terms: ["Groq"]))
    }

    /// スイッチの既定はオフ（Soniox と OpenAI は料金が増えるので、オンにするのは本人）。保存した値は読み戻せる
    @MainActor
    func testSwitchDefaultsOffAndPersists() {
        let suite = testDefaultsSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { removeTestDefaults(defaults, suite) }

        let store = ConfigStore(defaults: defaults)
        XCTAssertFalse(store.recognitionHintsEnabled)
        store.recognitionHintsEnabled = true
        XCTAssertTrue(ConfigStore(defaults: defaults).recognitionHintsEnabled)
    }
}
