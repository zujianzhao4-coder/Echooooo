"""AI-Native Memory Engine: per-segment insights, flashcards, follow-up chat, related memories, and mtime-cached Obsidian index."""

from __future__ import annotations

import json
import os
import re
import threading
from datetime import date, datetime
from pathlib import Path
from typing import Any, Callable
from urllib.parse import quote, urlparse

import httpx

from backend import diagnostics, storage, summarizer
from backend.config import EchoBeanConfig, load_config, resolve_path

_ASCII_TOKEN_RE = re.compile(r"[a-z0-9][a-z0-9_.-]{1,}")
_CJK_RUN_RE = re.compile(r"[\u4e00-\u9fff]+")
_SENTENCE_SPLIT_RE = re.compile(r"[。！？!?;\n]+")

_CJK_STOP_CHARS = frozenset(
    "的了呢吗吧啊呀哦么什哪些谁怎么如何为啥帮我请问道一下这个那些有无是在和与及或就也都才把被让给向从到过过去自己近期最近本周这周今天昨天总整理结说聊谈提及记录内容事情东西点条项"
)
_CJK_STOP_BIGRAMS = frozenset(
    {
        "最近", "近期", "帮我", "整理", "总结", "梳理", "一下", "哪些", "什么", "怎么", "如何",
        "关于", "有关", "请问", "这周", "本周", "上周", "今天", "昨天", "过去", "自己",
        "聊过", "说过", "提到", "记录", "核心", "主要", "内容", "东西", "有没有", "是否",
        "结合", "联合", "联动", "笔记", "文档", "知识", "识库", "一个", "我们", "可以", "就是",
        "这个", "那个", "然后", "因为", "所以", "但是", "如果", "需要", "进行", "通过",
    }
)
_ASCII_STOP_WORDS = frozenset(
    {
        "the", "and", "for", "that", "this", "with", "from", "have", "are", "was", "were",
        "not", "but", "you", "your", "http", "https", "www", "com", "org", "html", "web",
        "todo", "note", "notes", "video", "audio", "clip",
    }
)
_QUOTE_SIGNAL_WORDS = ("核心", "关键", "本质", "结论", "优势", "原则", "必须", "建议", "值得", "最重要", "其实", "应该")

_OBSIDIAN_MAX_FILE_BYTES = 512 * 1024
_OBSIDIAN_MAX_FILES = 400
_OBSIDIAN_CHUNK_TARGET = 400
_OBSIDIAN_CHUNK_MAX = 520
_OBSIDIAN_MAX_CHUNKS_PER_FILE = 40
_OBSIDIAN_DATE_RE = re.compile(r"\b(\d{4}-\d{2}-\d{2})\b")
_OBSIDIAN_DAILY_STEM_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_OBSIDIAN_FM_RE = re.compile(r"\A---\s*\n(.*?)\n---\s*(?:\n|$)", re.DOTALL)
_OBSIDIAN_H1_RE = re.compile(r"(?m)^#\s+(.+?)\s*$")
_OBSIDIAN_UNCHECKED_TODO_RE = re.compile(r"(?m)^\s*[-*+]\s+\[\s\]\s+")

_OBSIDIAN_CACHE_LOCK = threading.RLock()
_OBSIDIAN_CACHE: dict[str, dict[str, Any]] = {}
_OBSIDIAN_CACHE_STATS: dict[str, int] = {"hits": 0, "misses": 0}
_OBSIDIAN_CACHE_MAX_ENTRIES = 2000


def clear_obsidian_cache() -> None:
    with _OBSIDIAN_CACHE_LOCK:
        _OBSIDIAN_CACHE.clear()
        _OBSIDIAN_CACHE_STATS["hits"] = 0
        _OBSIDIAN_CACHE_STATS["misses"] = 0


def get_obsidian_cache_stats() -> dict[str, int]:
    with _OBSIDIAN_CACHE_LOCK:
        return {
            "entries": len(_OBSIDIAN_CACHE),
            "hits": int(_OBSIDIAN_CACHE_STATS["hits"]),
            "misses": int(_OBSIDIAN_CACHE_STATS["misses"]),
        }


def _is_loopback_base_url(base_url: str) -> bool:
    host = (urlparse((base_url or "").strip()).hostname or "").lower()
    return host in ("127.0.0.1", "localhost", "::1")


def _resolve_llm_target(cfg: EchoBeanConfig) -> tuple[str, str, str] | None:
    """Return (base_url, model, api_key) if a remote or local OpenAI-compatible LLM is usable."""
    provider = (cfg.llm_provider or "auto").strip().lower()
    if provider == "offline":
        return None

    api_key = summarizer._resolve_openai_api_key(cfg)
    base_url = (cfg.llm_base_url or "https://api.deepseek.com/v1").strip().rstrip("/")
    model = (cfg.llm_model or "deepseek-chat").strip()

    if provider in ("auto", "openai_compat") and api_key:
        return (base_url, model, api_key)

    if provider in ("auto", "openai_compat") and _is_loopback_base_url(base_url):
        return (base_url, model or "llama3.2", api_key or "local-llm")

    if provider == "auto":
        local_cands = diagnostics.detect_local_llm_candidates()
        for cand in local_cands:
            c_url = str(cand.get("base_url") or "").strip().rstrip("/")
            c_model = str(cand.get("default_model") or "").strip()
            if c_url and c_model:
                return (c_url, c_model, "local-llm")

    return None


def _call_chat_llm(
    messages: list[dict[str, str]],
    cfg: EchoBeanConfig,
    *,
    json_mode: bool = False,
    temperature: float = 0.25,
    timeout: float = 35.0,
) -> tuple[str, str] | None:
    """Invoke OpenAI-compatible chat completion endpoint and return (content, model_name)."""
    target = _resolve_llm_target(cfg)
    if target is None:
        return None
    base_url, model, api_key = target
    url = f"{base_url}/chat/completions"
    payload: dict[str, Any] = {
        "model": model,
        "messages": messages,
        "temperature": temperature,
    }
    if json_mode:
        payload["response_format"] = {"type": "json_object"}
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }
    try:
        resp = httpx.post(url, json=payload, headers=headers, timeout=timeout)
        if json_mode and resp.status_code in (400, 422):
            payload.pop("response_format", None)
            resp = httpx.post(url, json=payload, headers=headers, timeout=timeout)
        resp.raise_for_status()
        data = resp.json()
        choices = data.get("choices") or []
        if not choices:
            return None
        content = str(choices[0].get("message", {}).get("content") or "").strip()
        if not content:
            return None
        return content, model
    except Exception:
        return None


def _parse_json_object_from_text(raw: str) -> dict[str, Any] | None:
    text = (raw or "").strip()
    if not text:
        return None
    if text.startswith("```"):
        text = re.sub(r"^```(?:json)?\s*", "", text, flags=re.IGNORECASE)
        text = re.sub(r"\s*```$", "", text)
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        pass
    start = text.find("{")
    end = text.rfind("}")
    if start >= 0 and end > start:
        try:
            obj = json.loads(text[start : end + 1])
            return obj if isinstance(obj, dict) else None
        except json.JSONDecodeError:
            return None
    return None


def _split_clean_sentences(text: str) -> list[str]:
    raw = (text or "").strip()
    if not raw:
        return []
    cleaned = re.sub(r"【(?:分享文案|口播转写|标题|作者|图文笔记)】", " ", raw)
    parts: list[str] = []
    seen: set[str] = set()
    for seg in _SENTENCE_SPLIT_RE.split(cleaned):
        s = re.sub(r"\s+", " ", seg).strip(" -•*·\t\r\n")
        if len(s) < 4:
            continue
        if s not in seen:
            seen.add(s)
            parts.append(s)
    return parts


def _extract_lexical_terms(text: str) -> tuple[set[str], set[str]]:
    raw = text or ""
    low = raw.lower()
    ascii_terms = {
        tok for tok in _ASCII_TOKEN_RE.findall(low) if tok not in _ASCII_STOP_WORDS and len(tok) >= 2
    }
    cjk_bigrams: set[str] = set()
    for run in _CJK_RUN_RE.findall(raw):
        if len(run) >= 2:
            for idx in range(len(run) - 1):
                bg = run[idx : idx + 2]
                if bg not in _CJK_STOP_BIGRAMS and not (
                    bg[0] in _CJK_STOP_CHARS and bg[1] in _CJK_STOP_CHARS
                ):
                    cjk_bigrams.add(bg)
    return ascii_terms, cjk_bigrams


def _normalize_insights_dict(
    raw: dict[str, Any],
    *,
    mode: str,
    model: str,
    fallback: dict[str, Any],
) -> dict[str, Any]:
    one_liner = str(raw.get("one_liner") or "").strip() or fallback["one_liner"]

    def _clean_str_list(val: Any, fb: list[str], limit: int) -> list[str]:
        if isinstance(val, list):
            items = [str(x).strip() for x in val if str(x).strip()]
            if items:
                return list(dict.fromkeys(items))[:limit]
        return fb[:limit]

    key_points = _clean_str_list(raw.get("key_points"), fallback["key_points"], 5)
    golden_quotes = _clean_str_list(raw.get("golden_quotes"), fallback["golden_quotes"], 3)
    action_items = _clean_str_list(raw.get("action_items"), fallback["action_items"], 5)
    raw_tags = _clean_str_list(raw.get("tags"), fallback["tags"], 6)
    tags = [t.lstrip("#").strip() for t in raw_tags if t.lstrip("#").strip()]

    cards: list[dict[str, str]] = []
    raw_cards = raw.get("flashcards")
    if isinstance(raw_cards, list):
        for item in raw_cards:
            if not isinstance(item, dict):
                continue
            front = str(item.get("front") or item.get("question") or "").strip()
            back = str(item.get("back") or item.get("answer") or "").strip()
            if front and back:
                cards.append({"front": front[:160], "back": back[:280]})
    if not cards:
        cards = fallback["flashcards"]

    return {
        "one_liner": one_liner[:140],
        "key_points": key_points,
        "golden_quotes": golden_quotes,
        "action_items": action_items,
        "tags": list(dict.fromkeys(tags))[:6],
        "flashcards": cards[:4],
        "generated_at": storage.now_iso(),
        "mode": mode,
        "model": model,
    }


def _effective_transcript(task: dict[str, Any]) -> str:
    """Return non-empty polished_transcript when available, otherwise fall back to raw transcript."""
    meta = task.get("metadata")
    if isinstance(meta, dict):
        polished = str(meta.get("polished_transcript") or "").strip()
        if polished:
            return polished
    top_polished = str(task.get("polished_transcript") or "").strip()
    if top_polished:
        return top_polished
    return str(task.get("transcript") or "").strip()


def _generate_local_insights(task: dict[str, Any]) -> dict[str, Any]:
    """Deterministic extractive insights that always succeed offline in <1ms."""
    title = (task.get("title") or "未命名记录").strip()
    transcript = _effective_transcript(task)
    note = (task.get("highlight_note") or "").strip()
    meta = task.get("metadata") or {}
    platform = (task.get("platform") or "").strip()

    combined = "\n".join(p for p in (note, transcript) if p).strip()
    sentences = _split_clean_sentences(combined)

    # One-liner
    if sentences:
        first_sent = sentences[0]
        one_liner = first_sent if len(first_sent) <= 90 else first_sent[:87].rstrip() + "…"
    else:
        one_liner = f"关于「{title}」的本地记忆记录。"

    # Action items
    action_items: list[str] = []
    for sent in sentences:
        low = sent.lower()
        if any(kw in low for kw in summarizer._TODO_KEYWORDS):
            if sent not in action_items:
                action_items.append(sent[:140])
            if len(action_items) >= 5:
                break

    # Key points: prefer information-dense sentences
    scored_sents: list[tuple[float, int, str]] = []
    for idx, sent in enumerate(sentences):
        sc = 1.0
        if 12 <= len(sent) <= 130:
            sc += 1.5
        if idx == 0:
            sc += 0.8
        if any(w in sent for w in _QUOTE_SIGNAL_WORDS):
            sc += 1.4
        if re.search(r"\d+", sent):
            sc += 0.6
        scored_sents.append((sc, idx, sent))
    scored_sents.sort(key=lambda item: (-item[0], item[1]))
    key_points = [
        (s if len(s) <= 140 else s[:137].rstrip() + "…")
        for _, _, s in sorted(scored_sents[:4], key=lambda item: item[1])
    ]
    if not key_points:
        key_points = [one_liner]

    # Golden quotes
    quote_candidates = [
        s for s in sentences if any(w in s for w in _QUOTE_SIGNAL_WORDS) and 8 <= len(s) <= 120
    ]
    if not quote_candidates:
        quote_candidates = [s for s in sentences if 8 <= len(s) <= 120]
    golden_quotes = [s[:120] for s in quote_candidates[:2]]
    if not golden_quotes and one_liner:
        golden_quotes = [one_liner]

    # Tags
    tags: list[str] = []
    for t in meta.get("tags") or []:
        clean_t = str(t).lstrip("#").strip()
        if clean_t and clean_t not in tags:
            tags.append(clean_t)
    if platform and platform not in ("web", "generic", "unknown") and platform not in tags:
        tags.append(platform)
    for topic_tag in summarizer._extract_tags([{**task, "transcript": transcript}]):
        clean_tag = topic_tag.lstrip("#").strip()
        if clean_tag and clean_tag != "echobean" and clean_tag not in tags:
            tags.append(clean_tag)
    if not tags:
        tags = ["灵感记录" if task.get("kind") == "audio" else "知识剪藏"]

    # Flashcards (active recall Q&A cards)
    flashcards: list[dict[str, str]] = [
        {
            "front": f"「{title[:48]}」的核心要点是什么？",
            "back": one_liner,
        }
    ]
    if len(key_points) >= 2:
        flashcards.append(
            {
                "front": f"关于「{title[:40]}」，还有哪些关键细节值得复盘？",
                "back": "；".join(key_points[1:3])[:260],
            }
        )
    if action_items:
        flashcards.append(
            {
                "front": f"「{title[:40]}」对应的下一步行动项是什么？",
                "back": "；".join(action_items[:2])[:260],
            }
        )

    return {
        "one_liner": one_liner,
        "key_points": key_points[:5],
        "golden_quotes": golden_quotes[:3],
        "action_items": action_items[:5],
        "tags": tags[:6],
        "flashcards": flashcards[:4],
        "generated_at": storage.now_iso(),
        "mode": "local",
        "model": "local-extractive",
    }


def generate_segment_insights(
    task: dict[str, Any],
    cfg: EchoBeanConfig | None = None,
    *,
    force: bool = False,
) -> dict[str, Any]:
    """Generate structured insights + flashcards for a single recording or clip."""
    meta = task.get("metadata") or {}
    existing = meta.get("insights")
    if not force and isinstance(existing, dict) and existing.get("one_liner"):
        return existing

    cfg = cfg or load_config()
    local_fallback = _generate_local_insights(task)
    transcript = _effective_transcript(task)

    content = "\n".join(
        p
        for p in (
            f"标题：{task.get('title') or ''}",
            f"平台：{task.get('platform') or task.get('kind') or ''}",
            f"作者：{task.get('author') or ''}" if task.get("author") else "",
            f"备注：{task.get('highlight_note') or ''}" if task.get("highlight_note") else "",
            f"正文：\n{transcript[:3500]}",
        )
        if p
    )
    if not (transcript or (task.get("highlight_note") or "").strip()):
        return local_fallback

    messages = [
        {
            "role": "system",
            "content": (
                "你是 Echooooo 的 AI 知识提炼专家。请基于提供的录音或剪藏正文，"
                "严格输出 JSON 对象，包含以下字段："
                'one_liner (字符串, <=60字一句话核心结论), '
                'key_points (字符串数组, 2-5条核心要点), '
                'golden_quotes (字符串数组, 1-3条原话或精炼金句), '
                'action_items (字符串数组, 0-5条可执行待办), '
                'tags (字符串数组, 2-5个主题标签，不带#), '
                'flashcards (对象数组, 2-3张主动回忆学习闪卡，每项含 front 和 back)。'
                "严禁编造原文未提及的事实。"
            ),
        },
        {"role": "user", "content": content},
    ]
    llm_res = _call_chat_llm(messages, cfg, json_mode=True, temperature=0.2)
    if llm_res is not None:
        raw_reply, used_model = llm_res
        parsed = _parse_json_object_from_text(raw_reply)
        if parsed is not None:
            return _normalize_insights_dict(
                parsed,
                mode="llm",
                model=used_model,
                fallback=local_fallback,
            )

    return local_fallback


_AUTO_TITLE_RE = re.compile(
    r"^(?:语音切片|硬件自检|高光标记|视频剪藏|外部推送笔记)(?:\s+\d{1,2}:\d{2})?\s*$"
)
_CONTENT_PLATFORMS = frozenset({"youtube", "bilibili", "douyin", "xiaohongshu", "podcast"})


def _clean_title_for_similarity(title: str) -> str:
    cleaned = (title or "").strip()
    if _AUTO_TITLE_RE.match(cleaned):
        return ""
    return cleaned


def find_related_memories(
    task: dict[str, Any],
    all_tasks: list[dict[str, Any]],
    limit: int = 5,
) -> list[dict[str, Any]]:
    """Find historically related recordings/clips via CJK bigram, keyword, tag, and platform overlap."""
    target_id = str(task.get("id") or "")
    target_meta = task.get("metadata") or {}
    target_platform = (task.get("platform") or "").strip().lower()
    target_tags = {
        str(t).lstrip("#").strip().lower()
        for t in (
            list(target_meta.get("tags") or [])
            + list(((target_meta.get("insights") or {}).get("tags") or []))
        )
        if str(t).strip()
    }
    target_text = " ".join(
        p
        for p in (
            _clean_title_for_similarity(task.get("title") or ""),
            task.get("highlight_note") or "",
            _effective_transcript(task)[:2000],
            " ".join(target_tags),
        )
        if p
    )
    target_ascii, target_bigrams = _extract_lexical_terms(target_text)
    if not target_ascii and not target_bigrams and not target_tags:
        return []

    scored: list[dict[str, Any]] = []
    for other in all_tasks:
        other_id = str(other.get("id") or "")
        if not other_id or other_id == target_id:
            continue
        other_meta = other.get("metadata") or {}
        other_platform = (other.get("platform") or "").strip().lower()
        other_tags = {
            str(t).lstrip("#").strip().lower()
            for t in (
                list(other_meta.get("tags") or [])
                + list(((other_meta.get("insights") or {}).get("tags") or []))
            )
            if str(t).strip()
        }
        other_transcript = _effective_transcript(other)
        other_text = " ".join(
            p
            for p in (
                _clean_title_for_similarity(other.get("title") or ""),
                other.get("highlight_note") or "",
                other_transcript[:2000],
                " ".join(other_tags),
            )
            if p
        )
        if not other_text.strip():
            continue
        other_ascii, other_bigrams = _extract_lexical_terms(other_text)

        shared_ascii = sorted(target_ascii & other_ascii)
        shared_bigrams = sorted(target_bigrams & other_bigrams)
        shared_tags = sorted(target_tags & other_tags)

        lexical_hits = len(shared_ascii) + len(shared_bigrams) + len(shared_tags)
        if lexical_hits == 0:
            continue

        denom = max(
            2.0,
            (len(target_ascii | other_ascii) + len(target_bigrams | other_bigrams)) ** 0.35,
        )
        score = (
            len(shared_ascii) * 3.0
            + len(shared_bigrams) * 2.2
            + len(shared_tags) * 3.5
        ) / denom
        if (
            target_platform
            and other_platform
            and target_platform == other_platform
            and target_platform in _CONTENT_PLATFORMS
        ):
            score += 0.35

        shared_terms = list(dict.fromkeys([*shared_tags, *shared_ascii, *shared_bigrams]))[:6]
        snippet_src = (other_transcript or other.get("highlight_note") or other.get("title") or "").strip()
        snippet_clean = re.sub(r"\s+", " ", snippet_src)
        snippet = snippet_clean if len(snippet_clean) <= 140 else snippet_clean[:137].rstrip() + "…"

        scored.append(
            {
                "task_id": other_id,
                "date": str(other.get("date_str") or ""),
                "title": str(other.get("title") or "未命名记录"),
                "kind": str(other.get("kind") or "audio"),
                "platform": str(other.get("platform") or ""),
                "snippet": snippet,
                "score": round(score, 2),
                "shared_terms": shared_terms,
                "_created_at": str(other.get("created_at") or ""),
            }
        )

    scored.sort(key=lambda item: (item["score"], item["_created_at"]), reverse=True)
    result: list[dict[str, Any]] = []
    for item in scored[: max(1, min(20, int(limit)))]:
        item.pop("_created_at", None)
        result.append(item)
    return result


def suggest_followups(
    question: str,
    citations: list[dict[str, Any]] | None = None,
    task: dict[str, Any] | None = None,
) -> list[str]:
    """Produce 3 contextual follow-up questions to keep the memory conversation flowing."""
    followups: list[str] = []
    q_low = (question or "").lower()

    if task is not None:
        title = (task.get("title") or "这条记录").strip()[:28]
        if not any(k in q_low for k in ("待办", "行动", "todo", "计划")):
            followups.append(f"从「{title}」中提取可立即执行的待办事项")
        if not any(k in q_low for k in ("金句", "观点", "结论", "要点")):
            followups.append(f"总结「{title}」最核心的 3 个观点与金句")
        if not any(k in q_low for k in ("关联", "对比", "历史")):
            followups.append("结合我过去的相关记录，这条内容带来了哪些新启发？")
        if len(followups) < 3:
            followups.append(f"把「{title}」整理成 3 张复习闪卡")
        return followups[:3]

    top_title = ""
    if citations:
        for c in citations:
            t = str(c.get("title") or "").strip()
            if t and "每日总结" not in t:
                top_title = t[:24]
                break

    if not any(k in q_low for k in ("待办", "行动", "todo")):
        followups.append("把这些相关记忆汇总成一份优先级待办清单")
    if top_title:
        followups.append(f"展开讲讲「{top_title}」里的关键细节")
    if not any(k in q_low for k in ("趋势", "变化", "时间线")):
        followups.append("按时间线梳理我在这个主题上的想法演变")
    if len(followups) < 3:
        followups.append("有哪些与这个主题相关的 Obsidian 笔记需要补充？")
    return followups[:3]


def _build_local_segment_chat_answer(
    task: dict[str, Any],
    question: str,
    history: list[dict[str, str]],
    related_tasks: list[dict[str, Any]],
) -> str:
    title = (task.get("title") or "这条记录").strip()
    transcript = _effective_transcript(task)
    note = (task.get("highlight_note") or "").strip()
    insights = (task.get("metadata") or {}).get("insights")
    if not isinstance(insights, dict):
        insights = _generate_local_insights(task)

    q_low = question.lower()
    if any(k in q_low for k in ("待办", "行动", "todo", "action", "计划", "要做")):
        actions = insights.get("action_items") or []
        if actions:
            lines = [f"从「{title}」中提取到以下行动项："]
            lines.extend(f"- [ ] {item}" for item in actions)
            return "\n".join(lines)
        return f"「{title}」中未发现明确的待办指令，核心结论为：{insights.get('one_liner', '')}"

    if any(k in q_low for k in ("闪卡", "复习", "flashcard", "问答")):
        cards = insights.get("flashcards") or []
        if cards:
            lines = [f"基于「{title}」生成的复习闪卡："]
            for idx, card in enumerate(cards, start=1):
                lines.append(f"{idx}. **Q**：{card['front']}\n   **A**：{card['back']}")
            return "\n".join(lines)

    if any(k in q_low for k in ("金句", "引用", "原话")):
        quotes = insights.get("golden_quotes") or []
        if quotes:
            lines = [f"「{title}」中的关键原话："]
            lines.extend(f"> {q}" for q in quotes)
            return "\n".join(lines)

    if any(k in q_low for k in ("关联", "相关", "对比", "历史")):
        if related_tasks:
            lines = [f"与「{title}」主题最相关的历史记忆有 {len(related_tasks)} 条："]
            for rel in related_tasks[:3]:
                terms = "、".join(rel.get("shared_terms") or [])
                suffix = f"（共同主题：{terms}）" if terms else ""
                lines.append(f"- [{rel['date']}] **{rel['title']}**{suffix}：{rel['snippet']}")
            return "\n".join(lines)
        return f"当前本地记忆库中暂未找到与「{title}」直接重叠的历史记录。"

    # Lexical sentence retrieval inside this segment (+ prior user turn context for follow-ups)
    combined_q = question
    if history:
        prev_user = [
            str(m.get("content") or "").strip()
            for m in history[-4:]
            if str(m.get("role") or "").lower() == "user"
        ]
        if prev_user and len(question) <= 18:
            combined_q = f"{prev_user[-1]} {question}"

    q_ascii, q_bigrams = _extract_lexical_terms(combined_q)
    sentences = _split_clean_sentences("\n".join(p for p in (note, transcript) if p))
    matched_sents: list[tuple[float, str]] = []
    for sent in sentences:
        s_ascii, s_bigrams = _extract_lexical_terms(sent)
        score = len(q_ascii & s_ascii) * 2.5 + len(q_bigrams & s_bigrams) * 2.0
        if score > 0:
            matched_sents.append((score, sent))
    matched_sents.sort(key=lambda item: item[0], reverse=True)

    if matched_sents:
        lines = [f"根据「{title}」的原始记录，相关内容如下："]
        for _, sent in matched_sents[:3]:
            lines.append(f"- {sent}")
        if related_tasks:
            lines.append(
                f"\n关联历史记忆：[{related_tasks[0]['date']}] {related_tasks[0]['title']}"
            )
        return "\n".join(lines)

    # Overview fallback
    points = insights.get("key_points") or [insights.get("one_liner") or title]
    lines = [f"基于「{title}」的本地记录梳理如下：", f"- 核心结论：{insights.get('one_liner', '')}"]
    for pt in points[:3]:
        if pt != insights.get("one_liner"):
            lines.append(f"- 要点：{pt}")
    return "\n".join(lines)


def chat_with_segment(
    task: dict[str, Any],
    question: str,
    history: list[dict[str, str]] | None = None,
    related_tasks: list[dict[str, Any]] | None = None,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """Multi-turn follow-up Q&A anchored to a specific recording or video clip."""
    clean_q = (question or "").strip()
    if not clean_q:
        raise ValueError("question is required")

    cfg = cfg or load_config()
    clean_history: list[dict[str, str]] = []
    for turn in (history or [])[-10:]:
        if not isinstance(turn, dict):
            continue
        role = str(turn.get("role") or "").strip().lower()
        content = str(turn.get("content") or "").strip()
        if role in ("user", "assistant") and content:
            clean_history.append({"role": role, "content": content[:1200]})

    rel_list = list(related_tasks or [])
    related_ids = [str(r.get("task_id") or "") for r in rel_list[:5] if r.get("task_id")]

    context_parts = [
        f"标题：{task.get('title') or '未命名记录'}",
        f"日期：{task.get('date_str') or ''} | 类型：{task.get('kind') or ''} | 来源：{task.get('platform') or ''}",
    ]
    if task.get("author"):
        context_parts.append(f"作者：{task['author']}")
    if task.get("highlight_note"):
        context_parts.append(f"用户备注：{task['highlight_note']}")
    context_parts.append(f"完整正文：\n{_effective_transcript(task)[:4500]}")
    if rel_list:
        rel_lines = [
            f"- [{r['date']}] {r['title']}: {r['snippet']}" for r in rel_list[:3]
        ]
        context_parts.append("相关历史记忆参考：\n" + "\n".join(rel_lines))

    messages: list[dict[str, str]] = [
        {
            "role": "system",
            "content": (
                "你是 Echooooo 的单条记忆深度追问助手。"
                "请紧扣用户当前查看的录音或剪藏正文（及附带的相关历史记忆）进行准确、简洁、结构化的中文回答，"
                "支持多轮追问上下文，严禁编造原文未出现的事实。\n\n"
                + "\n".join(context_parts)
            ),
        },
        *clean_history,
        {"role": "user", "content": clean_q},
    ]

    mode = "local"
    model_name = "local-extractive"
    answer = ""
    llm_res = _call_chat_llm(messages, cfg, json_mode=False, temperature=0.25)
    if llm_res is not None:
        answer, model_name = llm_res
        mode = "llm"

    if not answer:
        answer = _build_local_segment_chat_answer(task, clean_q, clean_history, rel_list)

    return {
        "ok": True,
        "task_id": str(task.get("id") or ""),
        "question": clean_q,
        "answer": answer,
        "mode": mode,
        "model": model_name,
        "suggested_followups": suggest_followups(clean_q, task=task),
        "related_ids": related_ids,
    }


def _resolve_obsidian_search_root(cfg: EchoBeanConfig) -> tuple[Path | None, Path | None]:
    """Resolve the Obsidian vault root (walking up to 2 parents for `.obsidian`) and Echooooo dir."""
    raw = (cfg.obsidian_vault_dir or "").strip()
    if not raw:
        return None, None
    echo_dir = resolve_path(raw)
    try:
        home_dir = Path.home().resolve()
    except OSError:
        home_dir = Path.home()

    probe = echo_dir
    for _ in range(3):
        try:
            resolved_probe = probe.resolve()
        except OSError:
            resolved_probe = probe
        if resolved_probe == home_dir or resolved_probe == resolved_probe.parent:
            break
        try:
            if (probe / ".obsidian").is_dir():
                echo_resolved = echo_dir.resolve() if echo_dir.exists() else echo_dir
                return resolved_probe, echo_resolved
        except OSError:
            break
        probe = probe.parent

    try:
        if echo_dir.is_dir():
            resolved = echo_dir.resolve()
            return resolved, resolved
    except OSError:
        return None, None
    return None, None


def _clean_markdown_text(text: str) -> str:
    if not text:
        return ""
    s = text
    s = re.sub(r"```[^\n]*\n?", "\n", s)
    s = re.sub(r"!\[\[[^\]]+\]\]", " ", s)
    s = re.sub(r"!\[[^\]]*\]\([^)]+\)", " ", s)
    s = re.sub(r"\[\[([^\]|]+)\|([^\]]+)\]\]", r"\2", s)
    s = re.sub(r"\[\[([^\]]+)\]\]", r"\1", s)
    s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
    s = re.sub(r"<[^>]+>", " ", s)
    s = re.sub(r"(?m)^\s*#{1,6}\s+", "", s)
    s = re.sub(r"(?m)^\s*>\s*", "", s)
    s = re.sub(r"(?m)^\s*[-*+]\s+\[[ xX]\]\s*", "", s)
    s = re.sub(r"(?m)^\s*[-*+]\s+", "", s)
    s = re.sub(r"(?m)^\s*\d+\.\s+", "", s)
    s = re.sub(r"(?m)^\s*[-*_]{3,}\s*$", " ", s)
    s = re.sub(r"[`*_~]+", "", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s


def _parse_obsidian_markdown(raw_text: str, file_path: Path, mtime: float) -> tuple[str, str, str]:
    fm_title = ""
    fm_date = ""
    body = raw_text

    fm_match = _OBSIDIAN_FM_RE.match(raw_text)
    if fm_match:
        fm_block = fm_match.group(1)
        body = raw_text[fm_match.end() :]
        for line in fm_block.splitlines():
            stripped = line.strip()
            if not stripped or ":" not in stripped:
                continue
            key, val = stripped.split(":", 1)
            key_low = key.strip().lower()
            val_clean = val.strip().strip('"').strip("'").strip()
            if key_low == "title" and val_clean and not fm_title:
                fm_title = val_clean
            elif key_low == "date" and val_clean and not fm_date:
                dm = _OBSIDIAN_DATE_RE.search(val_clean)
                if dm:
                    fm_date = dm.group(1)

    title = fm_title
    if not title:
        h1_match = _OBSIDIAN_H1_RE.search(body)
        if h1_match:
            title = _clean_markdown_text(h1_match.group(1))
    if not title:
        title = file_path.stem

    note_date = fm_date
    if not note_date:
        stem_match = _OBSIDIAN_DATE_RE.search(file_path.stem)
        if stem_match:
            note_date = stem_match.group(1)
    if not note_date:
        note_date = datetime.fromtimestamp(mtime).astimezone().strftime("%Y-%m-%d")

    return title, note_date, body


def _chunk_obsidian_body(body: str) -> list[tuple[str, bool]]:
    if not body or not body.strip():
        return [("", False)]

    raw_blocks = re.split(r"\n\s*\n+|(?=\n#{1,6}\s+)", body)
    chunks: list[tuple[str, bool]] = []
    buf_parts: list[str] = []
    buf_len = 0
    buf_has_todo = False

    def _flush() -> None:
        nonlocal buf_parts, buf_len, buf_has_todo
        if buf_parts:
            chunks.append((" ".join(buf_parts).strip(), buf_has_todo))
            buf_parts = []
            buf_len = 0
            buf_has_todo = False

    for raw_block in raw_blocks:
        if len(chunks) >= _OBSIDIAN_MAX_CHUNKS_PER_FILE:
            break
        block_has_todo = bool(_OBSIDIAN_UNCHECKED_TODO_RE.search(raw_block))
        cleaned = _clean_markdown_text(raw_block)
        if not cleaned:
            continue

        if len(cleaned) > _OBSIDIAN_CHUNK_MAX:
            _flush()
            step = _OBSIDIAN_CHUNK_TARGET
            pos = 0
            while pos < len(cleaned) and len(chunks) < _OBSIDIAN_MAX_CHUNKS_PER_FILE:
                end = min(len(cleaned), pos + _OBSIDIAN_CHUNK_MAX - 40)
                chunks.append((cleaned[pos:end].strip(), block_has_todo))
                if end >= len(cleaned):
                    break
                pos += step
            continue

        if buf_len > 0 and buf_len + 1 + len(cleaned) > _OBSIDIAN_CHUNK_MAX:
            _flush()
            if len(chunks) >= _OBSIDIAN_MAX_CHUNKS_PER_FILE:
                break

        buf_parts.append(cleaned)
        buf_len += (1 if buf_len > 0 else 0) + len(cleaned)
        buf_has_todo = buf_has_todo or block_has_todo

        if buf_len >= _OBSIDIAN_CHUNK_TARGET:
            _flush()

    if len(chunks) < _OBSIDIAN_MAX_CHUNKS_PER_FILE:
        _flush()

    return chunks or [("", False)]


def _get_or_parse_obsidian_entry(
    fpath: Path,
    vault_root: Path,
    st: os.stat_result,
) -> dict[str, Any] | None:
    try:
        abs_path = str(fpath.resolve())
    except OSError:
        abs_path = str(fpath)

    with _OBSIDIAN_CACHE_LOCK:
        cached = _OBSIDIAN_CACHE.get(abs_path)
        if (
            cached is not None
            and cached["mtime_ns"] == st.st_mtime_ns
            and cached["size"] == st.st_size
            and cached["vault_root"] == str(vault_root)
        ):
            _OBSIDIAN_CACHE_STATS["hits"] += 1
            return cached

    try:
        raw_text = fpath.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return None
    if not raw_text.strip():
        return None

    title, note_date, body = _parse_obsidian_markdown(raw_text, fpath, st.st_mtime)
    try:
        rel_path = fpath.resolve().relative_to(vault_root).with_suffix("").as_posix()
    except Exception:
        rel_path = fpath.stem
    chunks = _chunk_obsidian_body(body)

    entry = {
        "abs_path": abs_path,
        "vault_root": str(vault_root),
        "mtime_ns": st.st_mtime_ns,
        "size": st.st_size,
        "title": title,
        "note_date": note_date,
        "rel_path": rel_path,
        "chunks": chunks,
    }
    with _OBSIDIAN_CACHE_LOCK:
        if len(_OBSIDIAN_CACHE) >= _OBSIDIAN_CACHE_MAX_ENTRIES:
            oldest_keys = list(_OBSIDIAN_CACHE.keys())[: _OBSIDIAN_CACHE_MAX_ENTRIES // 4]
            for k in oldest_keys:
                _OBSIDIAN_CACHE.pop(k, None)
        _OBSIDIAN_CACHE[abs_path] = entry
        _OBSIDIAN_CACHE_STATS["misses"] += 1
    return entry


def scan_obsidian_cached(
    *,
    cfg: EchoBeanConfig,
    today_date: date,
    window_days: int,
    features: dict[str, Any],
    summary_date_set: set[str],
    existing_snippets: set[str],
    scorer_fn: Callable[..., tuple[float, list[str]]],
    snippet_fn: Callable[[str, list[str], int], str],
    indexed_clip_paths: set[str] | None = None,
) -> tuple[list[dict[str, Any]], int]:
    """Incremental mtime-cached Obsidian Vault scanner for /api/ask."""
    vault_root, echo_dir = _resolve_obsidian_search_root(cfg)
    if vault_root is None:
        return [], 0

    echo_daily_dir: Path | None = None
    echo_sources_dir: Path | None = None
    echo_clips_dir: Path | None = None
    if echo_dir is not None:
        try:
            echo_daily_dir = (echo_dir / "Daily").resolve()
            echo_sources_dir = (echo_dir / "Sources").resolve()
            echo_clips_dir = (echo_dir / "Clips").resolve()
        except OSError:
            echo_daily_dir = echo_dir / "Daily"
            echo_sources_dir = echo_dir / "Sources"
            echo_clips_dir = echo_dir / "Clips"

    eligible: list[tuple[float, os.stat_result, Path]] = []
    try:
        for dirpath, dirnames, filenames in os.walk(vault_root, followlinks=False):
            dirnames[:] = [
                d
                for d in dirnames
                if not d.startswith(".") and d.lower() != "node_modules"
            ]
            current_dir = Path(dirpath)
            try:
                resolved_dir = current_dir.resolve()
            except OSError:
                resolved_dir = current_dir

            in_echo_daily = echo_daily_dir is not None and resolved_dir == echo_daily_dir
            in_echo_sources = echo_sources_dir is not None and resolved_dir == echo_sources_dir
            in_echo_clips = echo_clips_dir is not None and resolved_dir == echo_clips_dir

            for fname in filenames:
                if fname.startswith(".") or not fname.lower().endswith(".md"):
                    continue
                fpath = current_dir / fname
                stem = fpath.stem
                if in_echo_daily and _OBSIDIAN_DAILY_STEM_RE.match(stem) and stem in summary_date_set:
                    continue
                if in_echo_sources and stem.endswith("_Sources") and stem[:-8] in summary_date_set:
                    continue
                if in_echo_clips and indexed_clip_paths:
                    try:
                        resolved_fpath = str(fpath.resolve())
                    except OSError:
                        resolved_fpath = str(fpath)
                    if resolved_fpath in indexed_clip_paths:
                        continue
                try:
                    st = os.stat(fpath)
                except OSError:
                    continue
                if st.st_size <= 0 or st.st_size > _OBSIDIAN_MAX_FILE_BYTES:
                    continue
                eligible.append((st.st_mtime, st, fpath))
    except OSError:
        return [], 0

    eligible.sort(key=lambda triple: triple[0], reverse=True)
    selected = eligible[:_OBSIDIAN_MAX_FILES]
    scanned_count = len(selected)

    obsidian_candidates: list[dict[str, Any]] = []
    for _, st, fpath in selected:
        entry = _get_or_parse_obsidian_entry(fpath, vault_root, st)
        if entry is None:
            continue

        title = entry["title"]
        note_date = entry["note_date"]
        rel_path = entry["rel_path"]
        abs_path = entry["abs_path"]

        best_score = 0.0
        best_terms: list[str] = []
        best_chunk = ""
        for chunk_text, has_todo in entry["chunks"]:
            extra = rel_path + (" todo" if (has_todo and features["todo_intent"]) else "")
            score, matched_terms = scorer_fn(
                title=title,
                body_text=chunk_text,
                note_text="",
                extra_text=extra,
                is_highlight=False,
                kind="obsidian",
                date_str=note_date,
                today_date=today_date,
                window_days=window_days,
                features=features,
            )
            if score > best_score:
                best_score = score
                best_terms = matched_terms
                best_chunk = chunk_text

        if best_score <= 0.0:
            continue

        snippet = snippet_fn(best_chunk or title, best_terms, 160)
        norm_key = re.sub(r"\s+", "", snippet)[:80]
        if norm_key and norm_key in existing_snippets:
            continue

        obsidian_candidates.append(
            {
                "date": note_date,
                "time": "",
                "task_id": "",
                "kind": "obsidian",
                "title": title or rel_path,
                "snippet": snippet,
                "score": best_score,
                "full_text": best_chunk or title,
                "source_path": abs_path,
                "obsidian_url": "obsidian://open?path=" + quote(abs_path),
            }
        )

    obsidian_candidates.sort(key=lambda item: (item["score"], item["date"], item["title"]), reverse=True)
    return obsidian_candidates, scanned_count
