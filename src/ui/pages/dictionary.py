"""
辞書のページ

文字起こし・整形が終わった文章を貼り付ける直前に「変換元」→「変換先」へ機械置換するルールを編集する。
並び・文言は Mac 版 DictionaryTab と同じ（空のときの案内・一覧・下部の「追加」と注記）。
編集はその場で保存する（文字の入力は少し待ってまとめて保存、切り替え・追加・削除はすぐ保存）。

一覧の上に「取り込み」「書き出し」「AI に提案をもらう」を並べる（2026-11-29。Mac 版と同じ並び）。
取り込み・書き出しの書式と依頼文の組み立ては core の dictionary_import / dictionary_suggestion にある。
"""

from pathlib import Path
from typing import List, Optional

from PySide6.QtCore import QRectF, Qt
from PySide6.QtGui import QFont, QPainter
from PySide6.QtWidgets import (
    QApplication,
    QDialog,
    QFileDialog,
    QHBoxLayout,
    QLineEdit,
    QMenu,
    QStackedWidget,
    QVBoxLayout,
    QWidget,
)

from ...core import dictionary_import, dictionary_suggestion, symbol_filter
from ...utils.logger import get_logger
from .. import icons, theme
from ..components import CapsuleButton, MessageLabel, SettingRow, SettingsGroup, Switch, Text
from ..side_notch import marked_mime_data
from ..theme import Metrics, Theme
from .context import PageContext
from .dictionary_import_dialog import DictionaryImportDialog
from .widgets import BlockRow, SettingsPage, _centered_column

logger = get_logger(__name__)

_EMPTY_TITLE = "登録された置き換えがありません"
_EMPTY_HINT = "「追加」で、聞き間違えやすい言葉の置き換えを登録できます。"
_FOOTER = "貼り付け直前に置き換えます（部分一致・登録順）。"


class _EmptyIcon(QWidget):
    """空のときの案内の上に出す大きな本のアイコン（Mac の character.book.closed に当たる）。"""

    SIZE = 36

    def __init__(self, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self.setFixedSize(self.SIZE, self.SIZE)
        Theme.instance().changed.connect(self.update)

    def paintEvent(self, _event) -> None:  # noqa: N802
        painter = QPainter(self)
        icons.paint(painter, "book", QRectF(0, 0, self.SIZE, self.SIZE), theme.palette().text_secondary)


class _RuleRow(QWidget):
    """
    置換ルール 1 行（有効切り替え・変換元・→・変換先・削除）。

    Attributes:
        enabled / from_input / to_input / delete_button: 行の部品
    """

    def __init__(self, rule: dict, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        layout = QHBoxLayout(self)
        layout.setContentsMargins(
            Metrics.ROW_PADDING_H, Metrics.ROW_PADDING_V, Metrics.ROW_PADDING_H, Metrics.ROW_PADDING_V
        )
        layout.setSpacing(8)
        self.setMinimumHeight(Metrics.ROW_MIN_H)

        self.enabled = Switch(bool(rule.get("enabled", True)))
        self.enabled.setToolTip("この行を有効/無効にする")
        self.from_input = QLineEdit(str(rule.get("from", "")))
        self.from_input.setPlaceholderText("変換元")
        self.from_input.setFixedHeight(Metrics.FIELD_H)
        arrow = Text("→", size=13, role="secondary")
        self.to_input = QLineEdit(str(rule.get("to", "")))
        self.to_input.setPlaceholderText("変換先")
        self.to_input.setFixedHeight(Metrics.FIELD_H)
        self.delete_button = CapsuleButton("削除", kind="destructive")
        self.delete_button.setToolTip("この行を削除")

        layout.addWidget(self.enabled)
        layout.addWidget(self.from_input, 1)
        layout.addWidget(arrow)
        layout.addWidget(self.to_input, 1)
        layout.addWidget(self.delete_button)

    def rule(self) -> dict:
        """この行を保存形式（from / to / enabled）にする。"""
        return {
            "from": self.from_input.text().strip(),
            "to": self.to_input.text(),
            "enabled": self.enabled.isChecked(),
        }


class DictionaryPage(SettingsPage):
    """
    辞書のページ。

    Attributes:
        rows: いま並んでいるルール行（上から登録順）
        add_button: 「追加」ボタン
        stack: 空のときの案内（0）と一覧（1）の切り替え
    """

    def __init__(self, ctx: PageContext, parent: Optional[QWidget] = None) -> None:
        super().__init__("辞書", parent)
        self.ctx = ctx
        self.rows: List[_RuleRow] = []
        # 記号の設定を画面へ写している間は保存しない
        self._loading = False

        self._build_tools()
        self._build_hints()

        # 空のときの案内と一覧は同じ場所に重ね、どちらかを見せる（行の出し入れで下部が動かないように）
        self.stack = QStackedWidget()
        empty = QWidget()
        empty_layout = QVBoxLayout(empty)
        empty_layout.setContentsMargins(0, 40, 0, 40)
        empty_layout.setSpacing(6)
        empty_layout.addStretch(1)
        empty_layout.addWidget(_EmptyIcon(), 0, Qt.AlignmentFlag.AlignHCenter)
        title = Text(_EMPTY_TITLE, size=13, weight=QFont.Weight.Medium, role="secondary")
        title.setAlignment(Qt.AlignmentFlag.AlignHCenter)
        empty_layout.addWidget(title)
        hint = Text(_EMPTY_HINT, size=11, role="secondary", wrap=True)
        hint.setAlignment(Qt.AlignmentFlag.AlignHCenter)
        empty_layout.addWidget(hint)
        empty_layout.addStretch(1)
        self.stack.addWidget(empty)

        self.group = SettingsGroup()
        self.stack.addWidget(self.group)
        self.body.addWidget(self.stack)
        self._build_symbols()
        self.finish()

        # 下部（スクロールの外・区切り線の下に固定）: 左に「追加」、右に注記
        footer, footer_body = _centered_column(
            (Metrics.CONTENT_PADDING, 12, Metrics.CONTENT_PADDING, 16)
        )
        bar = QHBoxLayout()
        bar.setContentsMargins(Metrics.ROW_PADDING_H, 0, Metrics.ROW_PADDING_H, 0)
        bar.setSpacing(12)
        self.add_button = CapsuleButton("＋ 追加")
        bar.addWidget(self.add_button)
        bar.addStretch(1)
        bar.addWidget(Text(_FOOTER, size=11, role="secondary"))
        footer_body.addLayout(bar)
        self.layout().addWidget(footer)

        self.add_button.clicked.connect(self._on_add)
        self._build(self._saved_rules())
        self._load_symbols()
        self.symbol_switch.toggled.connect(self._on_symbol_toggled)
        self.hints_switch.toggled.connect(self._on_hints_toggled)
        for switch in self.keep_switches.values():
            switch.toggled.connect(self._save_keep_groups)

    # ----- 取り込み・書き出し・AI に提案をもらう -----

    def _build_tools(self) -> None:
        """一覧の上に、取り込み・書き出し・AI への依頼文のコピーと、その説明・知らせ欄を置く。"""
        group = self.add_group()
        block = BlockRow()
        bar = QHBoxLayout()
        bar.setContentsMargins(0, 0, 0, 0)
        bar.setSpacing(8)
        self.import_button = CapsuleButton("取り込み")
        self.export_button = CapsuleButton("書き出し")
        self.export_menu = QMenu(self.export_button)
        self.export_copy_action = self.export_menu.addAction("コピー")
        self.export_save_action = self.export_menu.addAction("ファイルに保存")
        self.suggest_button = CapsuleButton("AI に提案をもらう")
        bar.addWidget(self.import_button)
        bar.addWidget(self.export_button)
        bar.addWidget(self.suggest_button)
        bar.addStretch(1)
        block.body.addLayout(bar)
        block.body.addWidget(Text(dictionary_suggestion.EXPLANATION, size=11, role="secondary", wrap=True))
        # 結果の知らせ欄。空でも 2 行ぶんの高さを取り、出し入れで下の一覧が動かないようにする
        self.suggest_message = MessageLabel(lines=2)
        block.body.addWidget(self.suggest_message)
        group.add_row(block)

        self.import_button.clicked.connect(lambda: self.open_import())
        self.export_button.clicked.connect(self._show_export_menu)
        self.export_copy_action.triggered.connect(self._export_copy)
        self.export_save_action.triggered.connect(self._export_save)
        self.suggest_button.clicked.connect(self._copy_suggestion)

    def open_import(self, text: str = "") -> Optional[List[dict]]:
        """
        取り込みダイアログを開き、取り込まれたら一覧へ反映してすぐ保存する。

        Args:
            text: 最初から貼り付け欄に入れておく文

        Returns:
            取り込んだ後の辞書（キャンセルなら None）
        """
        dialog = DictionaryImportDialog(self._collect(), self, text=text)
        if dialog.exec() != QDialog.DialogCode.Accepted or dialog.result_rules is None:
            return None
        self._build(dialog.result_rules)
        self._save_now()
        return dialog.result_rules

    def _show_export_menu(self) -> None:
        """「書き出し」の下に「コピー」「ファイルに保存」を出す。"""
        self.export_menu.popup(self.export_button.mapToGlobal(self.export_button.rect().bottomLeft()))

    def _export_copy(self) -> None:
        """書き出しをクリップボードへコピーし、件数を知らせ欄に出す。"""
        rules = self._collect()
        QApplication.clipboard().setText(dictionary_import.export_text(rules))
        self.suggest_message.show_message(
            dictionary_import.export_copied_message(dictionary_import.export_count(rules)), "ok"
        )

    def _export_save(self) -> None:
        """書き出しをファイルに保存する（既定のファイル名は voicekey-dictionary.txt）。"""
        path, _ = QFileDialog.getSaveFileName(
            self,
            "ファイルに保存",
            str(Path.home() / dictionary_import.EXPORT_FILE_NAME),
            "テキスト (*.txt);;すべてのファイル (*)",
        )
        if not path:
            return
        rules = self._collect()
        try:
            Path(path).write_text(dictionary_import.export_text(rules), encoding="utf-8")
        except OSError as exc:
            logger.warning(f"辞書の書き出しを保存できなかった: {exc}")
            self.suggest_message.show_message(dictionary_import.EXPORT_FAILED_MESSAGE, "danger")
            return
        self.suggest_message.show_message(
            dictionary_import.export_saved_message(dictionary_import.export_count(rules)), "ok"
        )

    def _copy_suggestion(self) -> None:
        """AI への依頼文を組み立ててクリップボードへコピーする（履歴が 0 件ならコピーしない）。"""
        history = self.ctx.history.items() if self.ctx.history is not None else []
        text, count = dictionary_suggestion.build_request(history, self._collect())
        if count == 0:
            self.suggest_message.show_message(dictionary_suggestion.EMPTY_MESSAGE)
            return
        # 認識そのままの文が入るので、履歴にも残さず Mac にも送らない印を付ける
        QApplication.clipboard().setMimeData(marked_mime_data(text))
        self.suggest_message.show_message(dictionary_suggestion.copied_message(count), "ok")

    # ----- 辞書の言葉を認識エンジンにも渡す（Mac 版と同じ文言・同じ位置） -----

    def _build_hints(self) -> None:
        """「辞書の言葉を認識エンジンにも渡す」のスイッチを一覧の上に置く（既定はオフ）。"""
        group = self.add_group()
        self.hints_switch = Switch()
        group.add_row(SettingRow(
            "辞書の言葉を認識エンジンにも渡す",
            "「直したい表記」を、文字起こしの前に単語リストとして渡します。"
            "最初からその言葉として聞き取りやすくなります。渡せるのは Soniox・OpenAI・Groq です。"
            "Soniox と OpenAI は渡した言葉の分だけ料金が増えます（Groq は無料）。",
            self.hints_switch,
        ))

    def _on_hints_toggled(self, value: bool) -> None:
        if not self._loading:
            self.ctx.commit({"recognition_hints_enabled": value})

    # ----- 記号（Mac の 辞書 › 記号 と同じ中身） -----

    def _build_symbols(self) -> None:
        """「記号を自動で消す」と、消さずに残す記号の一覧を作る。"""
        self.add_section("記号")
        group = self.add_group()
        self.symbol_switch = Switch()
        group.add_row(SettingRow(
            "記号を自動で消す",
            "下の一覧でオフにした記号を入力から消します。一覧にない記号は変えません。"
            "英数字の途中にある一部の記号は残します。",
            self.symbol_switch,
        ))
        self.add_section("残す記号")
        keep_group = self.add_group()
        # ON にした記号は消さずに残す（id → スイッチ。並びは symbol_filter.GROUPS のまま）
        self.keep_switches = {}
        for gid, name, chars in symbol_filter.GROUPS:
            switch = Switch()
            # 「,，」のように詰めると読めないので 1 文字ずつ空けて見せる
            keep_group.add_row(SettingRow(name, " ".join(chars), switch))
            self.keep_switches[gid] = switch

    def _load_symbols(self) -> None:
        """保存されているスイッチ（認識エンジンへ渡す・記号）の設定を画面へ写す（保存はしない）。"""
        self._loading = True
        try:
            self.hints_switch.setChecked(bool(self.ctx.get("recognition_hints_enabled", False)))
            enabled = bool(self.ctx.get("symbol_removal_enabled", True))
            self.symbol_switch.setChecked(enabled)
            keep = self.ctx.get("symbol_keep_groups", None)
            if not isinstance(keep, list):
                keep = symbol_filter.DEFAULT_KEEP_GROUPS
            for gid, switch in self.keep_switches.items():
                switch.setChecked(gid in keep)
                # マスターが OFF のあいだは一覧を触れなくする（Mac の disabled と同じ）
                switch.setEnabled(enabled)
        finally:
            self._loading = False

    def _on_symbol_toggled(self, value: bool) -> None:
        for switch in self.keep_switches.values():
            switch.setEnabled(value)
        if not self._loading:
            self.ctx.commit({"symbol_removal_enabled": value})

    def _save_keep_groups(self, *_args) -> None:
        if self._loading:
            return
        keep = [gid for gid, switch in self.keep_switches.items() if switch.isChecked()]
        self.ctx.commit({"symbol_keep_groups": keep})

    # ----- 読み込み -----

    def _saved_rules(self) -> List[dict]:
        """保存されているルール（形の崩れた要素は飛ばす）。"""
        rules = self.ctx.get("replacements", []) or []
        return [rule for rule in rules if isinstance(rule, dict)]

    def _build(self, rules: List[dict]) -> None:
        """一覧をルールから作り直す。"""
        for row in self.rows:
            row.setParent(None)
            row.deleteLater()
        self.rows = []
        for rule in rules:
            self._append_row(rule)
        self._update_stack()

    def refresh(self) -> None:
        """
        ページを開いたとき。設定ファイルの手直しなどで中身が変わっていたときだけ作り直す。

        いつも作り直すと、書きかけの空の行（まだ保存されていない）が消えてしまうため。
        """
        saved = [
            {"from": str(r.get("from", "")), "to": str(r.get("to", "")), "enabled": bool(r.get("enabled", True))}
            for r in self._saved_rules()
        ]
        if saved != self._collect():
            self._build(saved)
        self._load_symbols()

    # ----- 行の出し入れ -----

    def _append_row(self, rule: dict) -> _RuleRow:
        row = _RuleRow(rule)
        row.enabled.toggled.connect(self._save_now)
        row.from_input.textChanged.connect(self._save_later)
        row.to_input.textChanged.connect(self._save_later)
        row.delete_button.clicked.connect(lambda _=False, r=row: self._on_delete(r))
        self.group.add_row(row)
        self.rows.append(row)
        return row

    def _update_stack(self) -> None:
        """ルールが無いときだけ空の案内を見せる。"""
        self.stack.setCurrentIndex(1 if self.rows else 0)

    def _on_add(self) -> None:
        """空の行を 1 つ足して、変換元へ入力を移す（変換元が空のあいだは保存されない）。"""
        row = self._append_row({})
        self._update_stack()
        row.from_input.setFocus()

    def _on_delete(self, row: _RuleRow) -> None:
        if row in self.rows:
            self.rows.remove(row)
        row.setParent(None)
        row.deleteLater()
        self._update_stack()
        self._save_now()

    # ----- 保存 -----

    def _collect(self) -> List[dict]:
        """並んでいる行を保存形式にする（変換元が空の行は捨てる）。"""
        return [rule for rule in (row.rule() for row in self.rows) if rule["from"]]

    def _save_now(self, *_args) -> None:
        self.ctx.commit({"replacements": self._collect()})

    def _save_later(self, *_args) -> None:
        # 1 文字ごとに書き込まないよう、入力が止まってからまとめて保存する
        self.ctx.commit_later({"replacements": self._collect()})
