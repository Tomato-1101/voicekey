"""
辞書の取り込みダイアログ

辞書ページの「取り込み」から開く。貼り付けた（またはファイルから読んだ）
「聞き取られた表記 → 直したい表記」の行を読み、既存の辞書と突き合わせた候補を並べる。
本人が選んで「M 件を取り込む」を押したときだけ辞書へ反映する（自動では取り込まない）。

読み方・突き合わせ・反映は src/core/dictionary_import.py の純ロジックに任せ、ここは画面だけを持つ。
文言は Mac 版の取り込みシートと同じ（仕様書 2-3）。
"""

from pathlib import Path
from typing import Dict, List, Optional, Tuple

from PySide6.QtCore import Qt
from PySide6.QtGui import QFont, QPainter
from PySide6.QtWidgets import (
    QDialog,
    QFileDialog,
    QHBoxLayout,
    QPlainTextEdit,
    QScrollArea,
    QVBoxLayout,
    QWidget,
)

from ...core import dictionary_import
from .. import theme
from ..components import CapsuleButton, MessageLabel, SettingRow, SettingsGroup, Switch, Text
from ..theme import Theme

_TITLE = "辞書を取り込む"
_DESCRIPTION = "1 行に 1 件、「聞き取られた表記 → 直したい表記」の形で貼り付けます。AI が出した答えをそのまま貼れます。"
_PLACEHOLDER = "ボイスキー → voicekey"
# 変換先が空の候補（その語を消すルール）の見せ方
_EMPTY_TARGET = "（消す）"
# 候補一覧の高さ（固定。候補の数で窓の大きさや下のボタンの位置が変わらないように）
_LIST_HEIGHT = 240


class DictionaryImportDialog(QDialog):
    """
    辞書の取り込みダイアログ。

    Attributes:
        editor: 貼り付け欄
        file_button: 「ファイルから読む」
        rows: いま並んでいる候補の行（候補, スイッチ）
        summary: 集計の 1 行（高さ固定）
        import_button: 「M 件を取り込む」（M = 0 なら押せない）
        result_rules: 取り込んだ後の辞書（accept したときだけ入る）
    """

    def __init__(self, rules: List[dict], parent: Optional[QWidget] = None, text: str = "") -> None:
        """
        Args:
            rules: いまの辞書（突き合わせに使う。ここでは書き換えない）
            parent: 親ウィジェット
            text: 最初から貼り付け欄に入れておく文（無ければ空）
        """
        super().__init__(parent)
        self.setWindowTitle(_TITLE)
        self.setModal(True)
        # 説明文の折り返しぶんは最小の高さの見積もりに入らない（窓が詰まって一覧と集計が重なる）ので、
        # 余裕を持った最小の大きさを決めておく
        self.setMinimumSize(480, 640)
        self.resize(560, 640)
        self._rules = [dict(rule) for rule in rules if isinstance(rule, dict)]
        self.rows: List[Tuple[dictionary_import.Candidate, Switch]] = []
        # 本人が手で切り替えたチェック。貼り付け欄を直して読み直しても、同じ候補なら選び方を保つ
        self._manual: Dict[Tuple[str, str], bool] = {}
        self._unreadable = 0
        self.result_rules: Optional[List[dict]] = None
        Theme.instance().changed.connect(self.update)

        root = QVBoxLayout(self)
        root.setContentsMargins(24, 20, 24, 20)
        root.setSpacing(10)

        root.addWidget(Text(_TITLE, size=20, weight=QFont.Weight.DemiBold))
        root.addWidget(Text(_DESCRIPTION, size=11, role="secondary", wrap=True))

        self.editor = QPlainTextEdit()
        self.editor.setPlaceholderText(_PLACEHOLDER)
        self.editor.setFixedHeight(140)
        root.addWidget(self.editor)

        file_bar = QHBoxLayout()
        file_bar.setSpacing(12)
        self.file_button = CapsuleButton("ファイルから読む")
        file_bar.addWidget(self.file_button)
        # ファイルを読めなかったときだけ文が出る（高さは固定）
        self.file_message = MessageLabel(lines=1)
        file_bar.addWidget(self.file_message, 1)
        root.addLayout(file_bar)

        # 候補の一覧（高さ固定でスクロール）
        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.scroll.setFrameShape(QScrollArea.Shape.NoFrame)
        self.scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.scroll.setFixedHeight(_LIST_HEIGHT)
        self.scroll.viewport().setAutoFillBackground(False)
        holder = QWidget()
        holder_layout = QVBoxLayout(holder)
        holder_layout.setContentsMargins(0, 0, 0, 0)
        holder_layout.setSpacing(0)
        self.group = SettingsGroup()
        holder_layout.addWidget(self.group)
        holder_layout.addStretch(1)
        self.scroll.setWidget(holder)
        root.addWidget(self.scroll)

        # スクロールで途中まで見えている行と集計の文字がくっついて見えないよう、少しあける
        root.addSpacing(4)
        self.summary = MessageLabel(lines=1)
        root.addWidget(self.summary)

        root.addStretch(1)
        buttons = QHBoxLayout()
        buttons.setSpacing(8)
        buttons.addStretch(1)
        self.cancel_button = CapsuleButton("キャンセル")
        self.import_button = CapsuleButton(dictionary_import.import_button_label(0), kind="primary")
        buttons.addWidget(self.cancel_button)
        buttons.addWidget(self.import_button)
        root.addLayout(buttons)

        self.editor.textChanged.connect(self._reparse)
        self.file_button.clicked.connect(self._on_read_file)
        self.cancel_button.clicked.connect(self.reject)
        self.import_button.clicked.connect(self._on_import)

        if text:
            self.editor.setPlainText(text)
        else:
            self._reparse()

    def paintEvent(self, _event) -> None:  # noqa: N802
        """窓の地色を塗る（設定画面と同じ 1 色の下地）。"""
        painter = QPainter(self)
        painter.fillRect(self.rect(), theme.palette().window)

    # ----- 読み直し -----

    def _reparse(self) -> None:
        """貼り付け欄の中身を読み直し、候補の一覧と集計を作り直す。"""
        for _candidate, switch in self.rows:
            row = switch.parentWidget()
            if row is not None:
                row.setParent(None)
                row.deleteLater()
        self.rows = []

        result = dictionary_import.parse(self.editor.toPlainText())
        self._unreadable = result.unreadable
        for candidate in dictionary_import.classify(result.pairs, self._rules):
            key = (candidate.source, candidate.target)
            checked = self._manual.get(key, candidate.checked) if candidate.selectable else False
            switch = Switch(checked)
            switch.setEnabled(candidate.selectable)
            title = f"{candidate.source} → {candidate.target or _EMPTY_TARGET}"
            row = SettingRow(title, candidate.note, switch)
            row.title_label.setWordWrap(True)
            switch.toggled.connect(lambda value, k=key: self._on_toggled(k, value))
            self.group.add_row(row)
            self.rows.append((candidate, switch))
        self._update_counts()

    def _on_toggled(self, key: Tuple[str, str], value: bool) -> None:
        self._manual[key] = value
        self._update_counts()

    def _selected(self) -> List[dictionary_import.Candidate]:
        """チェックされている候補。"""
        return [candidate for candidate, switch in self.rows if switch.isChecked()]

    def _update_counts(self) -> None:
        """集計とボタンの文字を今の選び方に合わせる。"""
        selected = len(self._selected())
        self.summary.show_message(
            dictionary_import.summary_text(len(self.rows), selected, self._unreadable)
        )
        self.import_button.setText(dictionary_import.import_button_label(selected))
        self.import_button.setEnabled(selected > 0)
        # 文字が変わってもボタンの幅を合わせ直す
        self.import_button.updateGeometry()

    # ----- ファイル -----

    def _on_read_file(self) -> None:
        """テキストファイルを選んで貼り付け欄に入れる（UTF-8・1MB 以下だけ）。"""
        path, _ = QFileDialog.getOpenFileName(
            self,
            "ファイルから読む",
            str(Path.home()),
            "テキスト (*.txt *.tsv *.md *.csv);;すべてのファイル (*)",
        )
        if not path:
            return
        self.load_file(Path(path))

    def load_file(self, path: Path) -> bool:
        """
        ファイルの中身を貼り付け欄に入れる。

        Args:
            path: 読むファイル

        Returns:
            読めたら True（読めなければ知らせ欄に理由を出し、貼り付け欄は変えない）
        """
        try:
            # 1MB を少し超える所まで読めば「大きすぎる」は判定できる（巨大なファイルを丸ごと読まない）
            with open(path, "rb") as handle:
                data = handle.read(dictionary_import.MAX_FILE_BYTES + 1)
        except OSError:
            data = None
        text = dictionary_import.decode_file(data) if data is not None else None
        if text is None:
            self.file_message.show_message(dictionary_import.READ_FAILED_MESSAGE, "danger")
            return False
        self.file_message.show_message("")
        self.editor.setPlainText(text)
        return True

    # ----- 取り込み -----

    def _on_import(self) -> None:
        """選んだ候補を辞書へ反映した一覧を作って閉じる（保存は辞書ページが行う）。"""
        selected = self._selected()
        if not selected:
            return
        self.result_rules = dictionary_import.apply(self._rules, selected)
        self.accept()
