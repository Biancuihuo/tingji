"""DeepSeek（本人 10-25 同意后台定时调用；不碰 Claude）。只用 JSON 输出。"""
import json
import time

import requests

from .config import secret, settings

S = requests.Session()
S.trust_env = False


def chat_json(system, user, fast=False, max_tokens=16000, retries=2):
    cfg = settings()
    model = cfg["llm_fast_model"] if fast else cfg["llm_model"]
    payload = {
        "model": model,
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
        "temperature": 0.3,
        "max_tokens": max_tokens if not fast else min(max_tokens, 8000),
        "response_format": {"type": "json_object"},
    }
    last = None
    for i in range(retries + 1):
        try:
            r = S.post("https://api.deepseek.com/chat/completions",
                       headers={"Authorization": f"Bearer {secret('deepseek')}"}, json=payload, timeout=300)
            r.raise_for_status()
            choice = r.json()["choices"][0]
            if choice.get("finish_reason") == "length" and "thinking" not in payload:
                # 思考把输出额度用光了，正文没写完或者一个字没有（11-13 实测：不到 2000 字的一段对话想了 1.6 万 token，
                # 正文为空；当天 4 件事因此成了「未整理的对话」）。下一次关掉思考直接写
                payload = {**payload, "thinking": {"type": "disabled"}}
                raise ValueError("思考用完了输出额度，正文没写完，关掉思考重试")
            return json.loads(choice["message"]["content"])
        except Exception as e:  # 网络、空内容、JSON 坏了都重试
            last = e
            time.sleep(3 * (i + 1))
    raise RuntimeError(f"DeepSeek 失败：{last}")
