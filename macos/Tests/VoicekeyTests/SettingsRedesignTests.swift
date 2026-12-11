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

    // MARK: - 整形プロンプト（1 本化 2026-11-29・見出し付きの箇条書きへ作り直し 2026-12-11）

    /// 既定の指示は 1 本の文（ひな形 4 種は廃止）。2026-12-11 に、あいさつの行・見出し付きの箇条書き・見本つきへ作り直した
    func testDefaultPromptIsSingleNewPrompt() {
        let prompt = TextFormatter.defaultPrompt
        XCTAssertTrue(prompt.hasPrefix(
            "あなたは音声入力ソフトの整形エンジンです。<<< と >>> の間にある話し言葉の文字起こしを、"))
        XCTAssertTrue(prompt.contains("\n\n消すもの:\n- 言いよどみ"))
        XCTAssertTrue(prompt.contains("- 言い直し。最後に言った形だけを残す"))
        XCTAssertTrue(prompt.contains("用件の切れ目で2〜3文に分ける"))
        // 本人が求めた形: あいさつは単独の行、3 つ以上並べた項目は「短い見出し＋『- 』の箇条書き」
        XCTAssertTrue(prompt.contains("あいさつを最初の行に単独で置き、空行をはさんで本文を始める"))
        XCTAssertTrue(prompt.contains("同じ種類の項目を3つ以上並べて話した部分"))
        XCTAssertTrue(prompt.contains("（「今日は何をやっていくかというと」→「今日のやること」"))
        // 番号付きは数えながら話した時だけ（続けて話した指示を番号に割らない）
        XCTAssertTrue(prompt.contains("数えながら話したときだけ、「1. 」の番号付きにする。それ以外に番号は付けない"))
        // 言いよどみだけの入力に「（空欄）」のような作り文を返させない
        XCTAssertTrue(prompt.contains("\n- 消すと何も残らないときは、原稿をそのまま返す\n"))
        // 日本語で書いた指示につられて、ほかの言語で話した文を日本語に訳さない（タイ語・ヒンディー語・ベトナム語で実際に訳された）
        XCTAssertTrue(prompt.contains(
            "\n- 話した言語のまま出力する。日本語以外（英語・韓国語・タイ語など）で話した文は、その言語のまま整える。日本語に訳さない\n"))
        // 見本は字下げを取った素の改行で入っている（箇条書きにする例と、しない例の両方）
        XCTAssertTrue(prompt.contains("\n\n見本:\n<<<\nお疲れ様です、"))
        XCTAssertTrue(prompt.contains("\n- 名刺\n- ノートパソコン\n- 充電器\n\n忘れないようにお願いします。\n\n<<<\n"))
        XCTAssertTrue(prompt.contains("\n>>>\nThings to pack for the trip\n- My passport\n"))
        XCTAssertTrue(prompt.hasSuffix("\n>>>\nこれって田中さんと佐藤さんにも送ったほうがいいんだっけ？"))
        XCTAssertFalse(prompt.contains("このプリセットで追加で許可される操作"))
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
