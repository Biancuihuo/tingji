"""录音豆的状态：录音器把它写在 status.json 的 bean 一项，这里翻成一句人话，命令行和 MCP 共用。"""
from datetime import datetime

from .config import TZ


def _hm(ms):
    d = datetime.fromtimestamp(ms / 1000, TZ)
    return d.strftime("%H:%M") if d.date() == datetime.now(TZ).date() else d.strftime("%m-%d %H:%M")


def describe(b):
    """b：status.json 里的 bean；录音器没开豆子（或老版本录音器）返回 None"""
    if not b:
        return None
    n = b.get("unsynced") or 0
    behind = ""
    if n and b.get("unsynced_from"):
        behind = (f"；豆子上还有 {n} 条没同步（最早 {_hm(b['unsynced_from'])} 开始，共约 {max(1, round((b.get('unsynced_seconds') or 0) / 60))} 分钟），"
                  "这段时间的记录还不全")
    kept = b.get("kept") or []
    if kept:
        behind += (f"；豆子上留着 {len(kept)} 条拉了 3 次都核对不过的（{', '.join(_hm(i * 1000) for i in kept[:3])} 开始），"
                   "后台已经有一份（缺的地方补了静音）；确认不要了，数据目录放 bean-command.json 写 {\"delete_file\": 编号} 删")
    if b.get("connected"):
        s = b.get("syncing")
        if s:
            return f"已连接，正在同步第 {s['n']}/{s['total']} 条（{int(s['fraction'] * 100)}%）{behind}"
        text = "已连接"
        if b.get("battery") is not None:
            text += f"，电量 {b['battery']}%"
        if b.get("recording"):
            text += "，正在录音（录完就同步过来）"
        return text + behind
    if "权限" in (b.get("error") or ""):
        return "没有蓝牙权限，连不上（系统设置 → 隐私与安全性 → 蓝牙，打开听记）"
    if b.get("last_seen"):
        return f"不在电脑旁边（最后连上 {_hm(b['last_seen'])}）；那之后豆子录的，要等它回到电脑旁边才同步得过来{behind}"
    return "还没连上过"
