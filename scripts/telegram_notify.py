#!/usr/bin/env python3
"""把 GitHub Release 同步到 Telegram 群。

环境变量:
  TELEGRAM_BOT_TOKEN  BotFather 给的 token（放 GitHub Secrets）
  TELEGRAM_CHAT_ID    私人群 chat_id，形如 -1001234567890（放 GitHub Secrets）
  RELEASE_TAG         要发布的 tag，例如 v1.2.4；留空取 latest
  GITHUB_REPOSITORY   owner/repo，Actions 自动提供
  GH_TOKEN            Actions 自动提供，用于 gh api 读 Release
  DRY_RUN=1           只打印消息，不真的发送（本地测试用）
"""
import html
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request


def gh_release(repo: str, tag: str) -> dict:
    path = f"repos/{repo}/releases/tags/{tag}" if tag else f"repos/{repo}/releases/latest"
    try:
        out = subprocess.check_output(["gh", "api", path], text=True, stderr=subprocess.DEVNULL)
        return json.loads(out)
    except Exception:
        # 本地无 gh 登录时走公开 REST（Actions 里有 GH_TOKEN 不会走到这里）
        req = urllib.request.Request(
            f"https://api.github.com/{path}",
            headers={"Accept": "application/vnd.github+json", "User-Agent": "lereader-telegram-notify"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())


def md_to_tg(text: str) -> str:
    """把 Release 说明的 Markdown 粗转成 Telegram HTML。"""
    lines = []
    for raw in (text or "").splitlines():
        line = raw.rstrip()
        if re.match(r"^#{1,6}\s", line):  # 标题 -> 加粗
            line = "<b>" + html.escape(re.sub(r"^#{1,6}\s*", "", line)) + "</b>"
            lines.append(line)
            continue
        line = html.escape(line)
        line = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", line)
        line = re.sub(r"`([^`]+)`", r"<code>\1</code>", line)
        line = re.sub(r"\[([^\]]+)\]\((https?://[^)]+)\)", r'<a href="\2">\1</a>', line)
        line = re.sub(r"^[-*]\s+", "• ", line)
        line = re.sub(r"^&gt;\s?", "", line)
        lines.append(line)
    # 压掉连续空行
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def build_message(rel: dict) -> tuple[str, list]:
    title = rel.get("name") or rel["tag_name"]
    body = md_to_tg(rel.get("body") or "")
    # 去掉与标题重复的首行加粗标题
    body = re.sub(r"^<b>" + re.escape(html.escape(title)) + r"</b>\n+", "", body)
    # Telegram 单条上限 4096，预留标题与尾部空间
    if len(body) > 3200:
        body = body[:3200].rsplit("\n", 1)[0] + "\n…（完整说明见 Release 页面）"
    text = f"🚀 <b>{html.escape(title)} 发布</b>\n\n{body}" if body else f"🚀 <b>{html.escape(title)} 发布</b>"
    buttons = []
    for a in rel.get("assets", []):
        if a["name"].endswith(".ipa"):
            buttons.append([{"text": f"⬇️ 下载 {a['name']}", "url": a["browser_download_url"]}])
    buttons.append([{"text": "📄 查看 Release", "url": rel["html_url"]}])
    return text, buttons


def main() -> int:
    repo = os.environ.get("GITHUB_REPOSITORY", "desire668/Lereader")
    tag = os.environ.get("RELEASE_TAG", "").strip()
    rel = gh_release(repo, tag)
    if rel.get("draft"):
        print(f"{rel['tag_name']} 是草稿，跳过")
        return 0
    text, buttons = build_message(rel)
    if os.environ.get("DRY_RUN") == "1":
        print(text)
        print(json.dumps(buttons, ensure_ascii=False, indent=2))
        return 0
    token = os.environ["TELEGRAM_BOT_TOKEN"].strip()
    chat_id = os.environ["TELEGRAM_CHAT_ID"].strip()
    payload = json.dumps({
        "chat_id": chat_id,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": True,
        "reply_markup": {"inline_keyboard": buttons},
    }).encode()
    req = urllib.request.Request(
        f"https://api.telegram.org/bot{token}/sendMessage",
        data=payload, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            result = json.loads(resp.read())
    except urllib.error.HTTPError as e:
        # 把 Telegram 返回的 description 打出来，否则只看到 HTTP 400 无从排查
        detail = e.read().decode(errors="replace")
        print(f"Telegram 发送失败 HTTP {e.code}: {detail}", file=sys.stderr)
        return 1
    if not result.get("ok"):
        print(f"Telegram 发送失败: {result}", file=sys.stderr)
        return 1
    print(f"已同步 {rel['tag_name']} 到 Telegram 群，message_id={result['result']['message_id']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
