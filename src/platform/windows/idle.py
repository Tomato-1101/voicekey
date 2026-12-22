"""
最後の操作（キー・マウス）からの経過時間（Windows）

見ていない間に同期の確認を減らすために使う。Windows 以外・取れないときは 0（＝操作中の扱い）。
"""

import ctypes
import sys


class _LastInputInfo(ctypes.Structure):
    _fields_ = [("cbSize", ctypes.c_uint), ("dwTime", ctypes.c_uint)]


def idle_seconds() -> float:
    """最後の操作からの秒数を返す。"""
    if not sys.platform.startswith("win"):
        return 0.0
    try:
        info = _LastInputInfo(ctypes.sizeof(_LastInputInfo), 0)
        if not ctypes.windll.user32.GetLastInputInfo(ctypes.byref(info)):
            return 0.0
        # どちらも起動からのミリ秒（32 ビットで一周する）なので、差も 32 ビットで取る
        elapsed = (ctypes.windll.kernel32.GetTickCount() - info.dwTime) & 0xFFFFFFFF
        return elapsed / 1000.0
    except Exception:
        return 0.0
