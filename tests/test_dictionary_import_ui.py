"""
辞書ページの「取り込み」「書き出し」「AI に提案をもらう」と取り込みダイアログのテスト

Qt はオフスクリーンで動かす。設定は一時ファイルの ConfigManager、履歴は一時フォルダの HistoryStore を使い、
本物の settings.yaml・history.json には触れない。クリップボードは偽物に差し替え、本物へは書かない。
"""

import os

# PySide6 の import より前に必ずオフスクリーン指定する
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml
from PySide6.QtCore import QEvent
from PySide6.QtWidgets import QApplication, QDialog

from src.config.config_manager import ConfigManager
from src.core.clipboard_history import is_excluded
from src.core import dictionary_suggestion
from src.core.history import HistoryStore

_app = QApplication.instance() or QApplication([])


class _FakeClipboard:
    """クリップボードの偽物（書かれた文を覚えるだけ）。"""

    def __init__(self):
        self.text = None

    def setText(self, text):  # noqa: N802 (Qt の命名に合わせる)
        self.text = text

    def setMimeData(self, mime):  # noqa: N802
        self.text, self.formats = mime.text(), mime.formats()


class TestImportDialog(unittest.TestCase):
    RULES = [{"from": "クロード", "to": "Claude", "enabled": True}]

    def setUp(self):
        from src.ui.pages.dictionary_import_dialog import DictionaryImportDialog

        self.dialog = DictionaryImportDialog(self.RULES)

    def tearDown(self):
        self.dialog.deleteLater()
        QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)

    def test_empty_state(self):
        """何も貼っていないときは候補 0 件で、取り込むボタンは押せない。"""
        self.assertEqual(self.dialog.summary.toolTip(), "候補 0 件（選択 0 件）・読めなかった行 0 行")
        self.assertEqual(self.dialog.import_button.text(), "0 件を取り込む")
        self.assertFalse(self.dialog.import_button.isEnabled())
        self.assertEqual(self.dialog.editor.placeholderText(), "ボイスキー → voicekey")

    def test_reparse_counts_and_import(self):
        """貼り付けると候補が並び、選んだものだけが辞書へ反映される。"""
        self.dialog.editor.setPlainText(
            "ボイスキー → voicekey\nクロード → Claude\nai → AI\n読めない行\nジェミニ → Gemini"
        )
        self.assertEqual(len(self.dialog.rows), 4)
        self.assertEqual(self.dialog.summary.toolTip(), "候補 4 件（選択 2 件）・読めなかった行 1 行")
        self.assertEqual(self.dialog.import_button.text(), "2 件を取り込む")
        # 登録済みは選べない
        registered = [s for c, s in self.dialog.rows if c.source == "クロード"][0]
        self.assertFalse(registered.isEnabled())
        # ジェミニを外して取り込む
        gemini = [s for c, s in self.dialog.rows if c.source == "ジェミニ"][0]
        gemini.setChecked(False)
        self.assertEqual(self.dialog.import_button.text(), "1 件を取り込む")
        self.dialog.import_button.click()
        self.assertEqual(self.dialog.result(), QDialog.DialogCode.Accepted)
        self.assertEqual(
            self.dialog.result_rules,
            self.RULES + [{"from": "ボイスキー", "to": "voicekey", "enabled": True}],
        )

    def test_manual_choice_survives_reparse(self):
        """手で切り替えた選び方は、貼り付け欄を直して読み直しても保つ。"""
        self.dialog.editor.setPlainText("ボイスキー → voicekey")
        self.dialog.rows[0][1].setChecked(False)
        self.dialog.editor.setPlainText("ボイスキー → voicekey\nジェミニ → Gemini")
        checked = {c.source: s.isChecked() for c, s in self.dialog.rows}
        self.assertEqual(checked, {"ボイスキー": False, "ジェミニ": True})

    def test_load_file(self):
        """UTF-8 のファイルは貼り付け欄に入り、読めないファイルは知らせを出して欄を変えない。"""
        with tempfile.TemporaryDirectory() as tmp:
            good = Path(tmp) / "ok.txt"
            good.write_text("ボイスキー → voicekey\n", encoding="utf-8")
            bad = Path(tmp) / "bad.txt"
            bad.write_bytes("あ → い".encode("shift_jis"))
            self.assertTrue(self.dialog.load_file(good))
            self.assertEqual(len(self.dialog.rows), 1)
            self.assertFalse(self.dialog.load_file(bad))
            self.assertEqual(len(self.dialog.rows), 1)
            self.assertNotEqual(self.dialog.file_message.toolTip(), "")
            self.assertFalse(self.dialog.load_file(Path(tmp) / "missing.txt"))


class TestDictionaryPageTools(unittest.TestCase):
    def setUp(self):
        patches = [
            mock.patch("src.utils.secrets.is_keyring_available", return_value=False),
            mock.patch("src.utils.secrets.get_api_key", return_value=None),
            mock.patch("src.core.audio_recorder.AudioRecorder.list_input_devices", return_value=[]),
            mock.patch("src.utils.autostart.is_supported", return_value=True),
            mock.patch("src.utils.autostart.is_enabled", return_value=False),
        ]
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        config_path = Path(self._tmp.name) / "settings.yaml"
        config_path.write_text(
            yaml.dump(
                {"language": "ja", "replacements": [{"from": "クロード", "to": "Claude", "enabled": True}]},
                allow_unicode=True,
            ),
            encoding="utf-8",
        )
        self.cm = ConfigManager(config_path=str(config_path))
        self.history = HistoryStore(Path(self._tmp.name) / "history.json")
        self.clipboard = _FakeClipboard()
        patcher = mock.patch.object(QApplication, "clipboard", return_value=self.clipboard)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _page(self):
        from src.ui.settings_window import SettingsWindow

        win = SettingsWindow(config_manager=self.cm, history=self.history)
        self.addCleanup(win.deleteLater)
        return win.page("dictionary")

    def test_hints_switch_defaults_off_and_saves(self):
        # 認識エンジンへ渡すスイッチは既定オフ（料金が増えるエンジンがあるので、オンにするのは本人）
        page = self._page()
        self.assertFalse(page.hints_switch.isChecked())
        page.hints_switch.setChecked(True)
        self.assertIs(self.cm.get("recognition_hints_enabled"), True)

    def test_suggestion_with_empty_history_does_not_copy(self):
        page = self._page()
        page.suggest_button.click()
        self.assertIsNone(self.clipboard.text)
        self.assertEqual(page.suggest_message.toolTip(), dictionary_suggestion.EMPTY_MESSAGE)

    def test_suggestion_copies_request(self):
        self.history.add("Claude を使う", raw="クロードを使う")
        self.history.add("こんにちは")
        page = self._page()
        page.suggest_button.click()
        self.assertIn("1. こんにちは\n2. 認識: クロードを使う\n   入力: Claude を使う", self.clipboard.text)
        self.assertIn("いまの辞書:\nクロード → Claude\n", self.clipboard.text)
        # 認識そのままの文が入るので、クリップボードの履歴に残さず Mac にも送らない
        self.assertTrue(is_excluded(self.clipboard.formats))
        self.assertEqual(page.suggest_message.toolTip(), dictionary_suggestion.copied_message(2))

    def test_export_copy(self):
        page = self._page()
        page.export_copy_action.trigger()
        self.assertEqual(
            self.clipboard.text,
            "# voicekey ユーザー辞書（聞き取られた表記 → 直したい表記）\nクロード → Claude\n",
        )
        # コピーできたことが知らせ欄で分かる（Mac と同じ文）
        self.assertEqual(page.suggest_message.toolTip(), "辞書 1 件をコピーしました。")

    def test_export_save(self):
        page = self._page()
        target = Path(self._tmp.name) / "out.txt"
        with mock.patch(
            "src.ui.pages.dictionary.QFileDialog.getSaveFileName", return_value=(str(target), "")
        ) as dialog:
            page.export_save_action.trigger()
        self.assertTrue(dialog.call_args[0][2].endswith("voicekey-dictionary.txt"))
        self.assertEqual(target.read_text(encoding="utf-8").splitlines()[1], "クロード → Claude")
        self.assertEqual(page.suggest_message.toolTip(), "辞書 1 件を保存しました。")

    def test_export_save_failure_shows_message(self):
        """保存できないときは、知らせ欄に Mac と同じ文を出す（例外の文をそのまま出さない）。"""
        page = self._page()
        target = Path(self._tmp.name) / "no-such-dir" / "out.txt"
        with mock.patch(
            "src.ui.pages.dictionary.QFileDialog.getSaveFileName", return_value=(str(target), "")
        ):
            page.export_save_action.trigger()
        self.assertEqual(
            page.suggest_message.toolTip(), "保存できませんでした。保存先を変えて試してください。"
        )

    def test_import_applies_and_saves(self):
        """ダイアログで取り込むと一覧に反映され、すぐ保存される。"""
        page = self._page()

        def fake_exec(dialog):
            dialog.editor.setPlainText("ボイスキー → voicekey\nクロード → Claude Code")
            dialog.import_button.click()
            return QDialog.DialogCode.Accepted

        with mock.patch("src.ui.pages.dictionary.DictionaryImportDialog.exec", fake_exec):
            page.import_button.click()
        expected = [
            {"from": "クロード", "to": "Claude Code", "enabled": True},
            {"from": "ボイスキー", "to": "voicekey", "enabled": True},
        ]
        self.assertEqual([row.rule() for row in page.rows], expected)
        page.ctx.flush()
        self.assertEqual(ConfigManager(config_path=self.cm.config_path).get("replacements"), expected)

    def test_import_cancel_changes_nothing(self):
        page = self._page()
        # 差し替えは普通の関数で行う。MagicMock をクラスの属性に置くと、ダイアログがシグナルを
        # 接続する時に PySide6 がクラスの中身を調べて異常終了する（Python 3.14.3＋PySide6 6.11 で確認）
        def fake_exec(dialog):
            return QDialog.DialogCode.Rejected

        with mock.patch("src.ui.pages.dictionary.DictionaryImportDialog.exec", fake_exec):
            self.assertIsNone(page.open_import("ボイスキー → voicekey"))
        self.assertEqual([row.rule()["from"] for row in page.rows], ["クロード"])


if __name__ == "__main__":
    unittest.main()
