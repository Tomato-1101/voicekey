//
//  SettingsRedesignTests.swift
//  設定画面の作り直し（2026-10-19）の純ロジック部分の単体テスト
//
//  - 文字起こしエンジン＋モデルを 1 つのポップアップにした選択肢の並び・表示名
//    （一覧外の保存値が消えない／Apple ローカルはエンジン名だけ、の退行は見た目だけでは気付きにくい）
//  - 整形プロンプトのひな形（標準は既定文そのもの・ほかは共通ルールを保ったまま末尾だけ差し替え）
//  - 新しい設定タブの id が既存と重ならず、保存済みの最後のタブの復元で壊れないこと
//

import XCTest
@testable import voicekey

@MainActor
final class SettingsRedesignTests: XCTestCase {

    // MARK: - エンジン＋モデルのポップアップ

    /// 選べるエンジンのモデルはすべて、ちょうど 1 回ずつポップアップに出る
    func testEveryKnownModelAppearsOnce() {
        let groups = EngineModelCatalog.groups(current: EngineModelChoice(backend: .soniox, model: "stt-rt-v5"))
        let ids = groups.flatMap { $0.options.map(\.id) }
        for backend in Backend.selectableCases {
            for model in backend.knownModels {
                let choice = EngineModelChoice(backend: backend, model: model)
                XCTAssertEqual(ids.filter { $0 == choice }.count, 1, "\(backend.rawValue)/\(model) がちょうど 1 回出ること")
            }
        }
    }

    /// 同じ提供元のエンジン（OpenAI の通常とライブ）は 1 つの見出しにまとまる
    func testSameProviderIsGroupedUnderOneHeading() {
        let groups = EngineModelCatalog.groups(
            current: EngineModelChoice(backend: .openai, model: "gpt-transcribe"),
            selectable: [.soniox, .openai, .openaiLive, .groq]
        )
        XCTAssertEqual(groups.count, 3)
        let openAI = groups.first { $0.title == "OpenAI" }
        XCTAssertEqual(openAI?.options.map(\.id.backend), [.openai, .openaiLive])
        // 見出しの下はモデル名だけ（提供元は見出しにある）。ライブは見分けが付くように印を付ける
        XCTAssertEqual(openAI?.options.map(\.label), ["gpt-transcribe", "gpt-live-transcribe（ライブ）"])
    }

    /// 選択肢が 1 つの提供元は見出しを付けず「提供元 · モデル」の 1 項目にする
    func testSingleOptionProviderHasNoHeading() {
        let groups = EngineModelCatalog.groups(
            current: EngineModelChoice(backend: .soniox, model: "stt-rt-v5"),
            selectable: [.soniox]
        )
        XCTAssertEqual(groups.count, 1)
        XCTAssertNil(groups[0].title)
        XCTAssertEqual(groups[0].options.map(\.label), ["Soniox · stt-rt-v5（おすすめ）"])
    }

    /// 「（おすすめ）」は一覧全体で 1 つ（Soniox）だけ。提供元ごとの既定モデルには付けない
    func testProviderDefaultModelIsNotMarked() {
        let groups = EngineModelCatalog.groups(
            current: EngineModelChoice(backend: .elevenlabs, model: "scribe_v2"),
            selectable: [.elevenlabs]
        )
        XCTAssertEqual(groups.first?.title, "ElevenLabs")
        XCTAssertEqual(groups.first?.options.map(\.label), ["scribe_v2", "scribe_v1"])
    }

    /// 一覧に無い保存済みモデル（自由入力・旧モデル）も、選択状態のまま見えるように残る
    func testCustomSavedModelStaysVisible() {
        let custom = EngineModelChoice(backend: .soniox, model: "stt-rt-preview")
        let groups = EngineModelCatalog.groups(current: custom, selectable: [.soniox, .groq])
        let ids = groups.flatMap { $0.options.map(\.id) }
        XCTAssertTrue(ids.contains(custom))
        // 2 つになった Soniox は見出し付きになる
        XCTAssertEqual(groups.first?.title, "Soniox")
    }

    /// 閉じたポップアップの表示は「実プロバイダー名 · モデル名」。Apple ローカルはエンジン名だけ
    func testClosedTitle() {
        XCTAssertEqual(EngineModelCatalog.title(EngineModelChoice(backend: .soniox, model: "stt-rt-v5")),
                       "Soniox · stt-rt-v5")
        XCTAssertEqual(EngineModelCatalog.title(EngineModelChoice(backend: .elevenlabs, model: "scribe_v1")),
                       "ElevenLabs · scribe_v1")
        XCTAssertEqual(EngineModelCatalog.title(EngineModelChoice(backend: .appleLocal, model: "オンデバイス音声認識")),
                       Backend.appleLocal.label)
    }

    // MARK: - 整形プロンプト（1 本化・2026-11-29）

    /// 既定の指示は新しい 1 本の文（ひな形 4 種は廃止）。言い直し・長い文を分ける・番号付きまで既定に含む
    func testDefaultPromptIsSingleNewPrompt() {
        XCTAssertTrue(TextFormatter.defaultPrompt.hasPrefix(
            "あなたは音声入力ソフトの整形エンジンです。<<< と >>> の間にある話し言葉の文字起こしを、"))
        XCTAssertTrue(TextFormatter.defaultPrompt.contains("\n\n消すもの:\n- 言いよどみ"))
        XCTAssertTrue(TextFormatter.defaultPrompt.contains("言い直したときは最後に言った形だけを残す"))
        XCTAssertTrue(TextFormatter.defaultPrompt.contains("用件の切れ目で「。」を打って2〜3文に分ける"))
        // 例の中の改行（番号付きの見本）が、字下げを取った素の改行で入っている
        XCTAssertTrue(TextFormatter.defaultPrompt.contains("「やることが3つあります。\n1. Aを送ること\n2. Bを変えること\n3. Cを取ること」"))
        XCTAssertTrue(TextFormatter.defaultPrompt.contains("文を分けても、丁寧さと言い方は話したまま"))
        // 日本語で書いた指示につられて、ほかの言語で話した文を日本語に訳さない（タイ語・ヒンディー語・ベトナム語で実際に訳された）
        XCTAssertTrue(TextFormatter.defaultPrompt.contains(
            "\n- 話した言語のまま出力する。日本語以外（英語・韓国語・タイ語など）で話した文は、その言語のまま整える。日本語に訳さない\n"))
        XCTAssertTrue(TextFormatter.defaultPrompt.hasSuffix("- 質問は質問のまま、依頼は依頼のまま残す"))
        XCTAssertFalse(TextFormatter.defaultPrompt.contains("このプリセットで追加で許可される操作"))
    }

    /// 空の指示は既定文、書き換えた指示はそのまま使う（共通フッターは後ろに付く）
    func testSystemPromptUsesDefaultOnlyWhenEmpty() {
        let fallback = TextFormatter.systemPrompt(prompt: "  \n")
        XCTAssertTrue(fallback.hasPrefix(TextFormatter.defaultPrompt + "\n\n重要: <<< と >>> の間は"))
        let custom = TextFormatter.systemPrompt(prompt: "自分で書いた指示")
        XCTAssertTrue(custom.hasPrefix("自分で書いた指示\n\n重要: <<< と >>> の間は"))
        XCTAssertFalse(custom.contains(TextFormatter.defaultPrompt))
    }

    /// 「既定の指示／自分で書き換えた指示」の 2 通りの判定（空欄と前後の空白は既定扱い）
    func testIsDefaultPrompt() {
        XCTAssertTrue(TextFormatter.isDefaultPrompt(""))
        XCTAssertTrue(TextFormatter.isDefaultPrompt(TextFormatter.defaultPrompt + "\n"))
        XCTAssertFalse(TextFormatter.isDefaultPrompt("自分で書いた指示"))
    }

    // MARK: - 設定タブ

    /// タブの id は重ならない（保存済みの最後のタブを数値で復元するため）
    func testSettingsTabIDsAreUnique() {
        let ids = MainWindowView.settingsTabIDs
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.contains(MainWindowView.TabID.prompt))
        XCTAssertTrue(ids.contains(MainWindowView.TabID.inputBasics))
        XCTAssertTrue(ids.contains(MainWindowView.TabID.general))
    }

    /// プロンプトのタブは「音声入力」の中で、録音キー 2 のすぐ後ろ
    func testPromptTabFollowsSlot2() {
        let items = MainWindowView.settingsNavItems
        guard let slot2 = items.firstIndex(where: { $0.id == MainWindowView.TabID.slot2 }) else {
            return XCTFail("録音キー 2 のタブが無い")
        }
        XCTAssertEqual(items[slot2 + 1].id, MainWindowView.TabID.prompt)
        XCTAssertEqual(items[slot2 + 1].section, "音声入力")
    }

    /// 保存済みの最後のタブが新しいタブでも、そのまま復元できる
    func testNewTabsRestore() {
        let ids = MainWindowView.settingsTabIDs
        XCTAssertEqual(MainWindowScreen.sanitizedTab(MainWindowView.TabID.prompt, validTabs: ids), MainWindowView.TabID.prompt)
        XCTAssertEqual(MainWindowScreen.sanitizedTab(MainWindowView.TabID.inputBasics, validTabs: ids),
                       MainWindowView.TabID.inputBasics)
    }
}
