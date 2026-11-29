//
//  DictionaryImportSheet.swift
//  「辞書と数字」ページの「取り込み」で出すシート
//
//  貼り付け欄の内容が変わるたびに `DictionaryImport` で読み直し、候補の一覧・集計を出す。
//  取り込むのは本人が「M 件を取り込む」を押したときだけ（URL から開いたときも自動では取り込まない）。
//  一覧・集計は高さを固定する（候補の数や文の長さで枠・ボタンの位置が動かないように）。
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryImportSheet: View {
    @ObservedObject var config: ConfigStore
    /// 閉じる（取り込んだとき・キャンセルのとき）
    var onClose: () -> Void

    /// 貼り付け欄
    @State private var text: String
    /// 読んだ結果（貼り付け欄が変わるたびに作り直す）
    @State private var parsed = DictionaryImport.ParseResult(entries: [], unreadableLines: 0)
    /// 今の辞書と突き合わせた候補
    @State private var candidates: [DictionaryImport.Candidate] = []
    /// 本人が切り替えたチェック（from → 選んだか）。貼り付け欄を直しても、同じ語の選択は保つ
    @State private var choices: [String: Bool] = [:]
    /// 「ファイルから読む」で読めなかったときの一言（読めたら消す）
    @State private var fileError: String?

    init(config: ConfigStore, initialText: String = "", onClose: @escaping () -> Void) {
        self.config = config
        self.onClose = onClose
        _text = State(initialValue: initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("辞書を取り込む")
                .font(.title2.weight(.bold))
            Text("1 行に 1 件、「聞き取られた表記 → 直したい表記」の形で貼り付けます。AI が出した答えをそのまま貼れます。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 140)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                )
                .overlay(alignment: .topLeading) {
                    // TextEditor にはプレースホルダが無いので、空のときだけ薄く重ねる
                    if text.isEmpty {
                        Text("ボイスキー → voicekey")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }

            HStack {
                Button("ファイルから読む") { readFile() }
                // 読めなかった理由（ボタンの横の空きに出すので、出し入れで枠は動かない）
                Text(fileError ?? "")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            candidateList
                .frame(height: 200)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            Text(DictionaryImport.summary(
                candidateCount: candidates.count, selectedCount: selectedCandidates.count,
                unreadableLines: parsed.unreadableLines))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: 18, alignment: .leading)

            HStack {
                Spacer(minLength: 0)
                Button("キャンセル") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("\(selectedCandidates.count) 件を取り込む") { importSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedCandidates.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear { reparse() }
        .onChange(of: text) { _, _ in reparse() }
    }

    /// 候補の一覧（高さ固定でスクロール）
    @ViewBuilder private var candidateList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(candidates) { candidate in
                    row(candidate)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
    }

    /// 候補 1 行（チェック・from → to・注記）
    private func row(_ candidate: DictionaryImport.Candidate) -> some View {
        Toggle(isOn: Binding(
            get: { isSelected(candidate) },
            set: { choices[candidate.id] = $0 }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(candidate.entry.from)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    // to が空＝その語を消すルール。空のままだと読み損ねに見えるので「（消す）」と出す
                    if candidate.entry.to.isEmpty {
                        Text(DictionaryImport.emptyTargetLabel)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(candidate.entry.to)
                    }
                }
                if let note = candidate.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!candidate.isSelectable)
    }

    /// 選んでいる候補（登録済み・同じ文字は選べないので入らない）
    private var selectedCandidates: [DictionaryImport.Candidate] {
        candidates.filter(isSelected)
    }

    private func isSelected(_ candidate: DictionaryImport.Candidate) -> Bool {
        candidate.isSelectable && (choices[candidate.id] ?? candidate.isSelectedByDefault)
    }

    /// 貼り付け欄を読み直す
    private func reparse() {
        parsed = DictionaryImport.parse(text)
        candidates = DictionaryImport.candidates(for: parsed.entries, existing: config.replacements)
    }

    /// 選んだ候補を辞書へ入れて閉じる（保存は ConfigStore が自動で行う）
    private func importSelected() {
        let selected = selectedCandidates
        guard !selected.isEmpty else { return }
        config.replacements = DictionaryImport.apply(selected, to: config.replacements)
        ActionLog.shared.write("ui", "[辞書] 取り込み \(selected.count) 件")
        onClose()
    }

    /// テキストファイルを選んで貼り付け欄へ入れる（1MB 超・UTF-8 でないものは読まない）
    private func readFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.text]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch DictionaryImport.readText(at: url) {
        case .success(let content):
            text = content
            fileError = nil
        case .failure(let error):
            ActionLog.shared.write("ui", "[辞書] ファイルを読まなかった: \(error.reason)")
            fileError = DictionaryImport.readFailedMessage
        }
    }
}
