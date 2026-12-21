#!/usr/bin/env python3
"""Generate reproducible binary plist .shortcut workflows for Echooooo iOS.

These files are intentionally stored unsigned in version control so zero
personal Apple ID certificates are leaked into the repository. On a Mac, the
owner can open them via macOS Shortcuts (iCloud-synced to iPhone) or run:

    shortcuts sign --mode people-who-know-me \\
        -i shortcuts/Echooooo_Clip.shortcut -o ~/Desktop/Echooooo_Clip.shortcut
"""

from __future__ import annotations

import pathlib
import plistlib
import uuid

NAMESPACE = uuid.UUID("7D3C5A9E-4B18-4D2B-9A41-6F0E8C3E9B12")
SHORTCUTS_DIR = pathlib.Path(__file__).resolve().parent


def _deterministic_uuid(name: str) -> str:
    return str(uuid.uuid5(NAMESPACE, name)).upper()


def _token_string(prefix: str, attachment: dict) -> dict:
    offset = len(prefix)
    return {
        "WFSerializationType": "WFTextTokenString",
        "Value": {
            "string": f"{prefix}\uFFFC",
            "attachmentsByRange": {
                f"{{{offset}, 1}}": attachment,
            },
        },
    }


def build_clip_shortcut() -> dict:
    detect_link_uuid = _deterministic_uuid("echobean-clip-detect-link")
    cond_group_uuid = _deterministic_uuid("echobean-clip-cond-group")
    first_item_uuid = _deterministic_uuid("echobean-clip-first-url")
    fallback_text_uuid = _deterministic_uuid("echobean-clip-fallback-text")
    cond_end_uuid = _deterministic_uuid("echobean-clip-cond-end")
    urlencode_uuid = _deterministic_uuid("echobean-clip-urlencode")
    openurl_uuid = _deterministic_uuid("echobean-clip-openurl")

    return {
        "WFWorkflowClientVersion": "2612.0.4",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 4282601983,
            "WFWorkflowIconGlyphNumber": 59781,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": [
            "WFURLContentItem",
            "WFSafariWebPageContentItem",
            "WFStringContentItem",
            "WFArticleContentItem",
        ],
        "WFWorkflowNoInputBehavior": {
            "Name": "WFWorkflowNoInputBehaviorAskForInput",
            "Parameters": {
                "ItemClass": "WFStringContentItem",
                "Prompt": "粘贴视频、播客或网页链接（支持抖音/B站/小红书/YouTube/小宇宙）",
            },
        },
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [
            "ActionExtension",
            "NCWidget",
        ],
        "WFWorkflowActions": [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.detect.link",
                "WFWorkflowActionParameters": {
                    "UUID": detect_link_uuid,
                    "WFInput": {
                        "Value": {"Type": "ExtensionInput"},
                        "WFSerializationType": "WFTextTokenAttachment",
                    },
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": cond_group_uuid,
                    "WFCondition": 100,
                    "WFControlFlowMode": 0,
                    "WFInput": {
                        "Type": "Variable",
                        "Variable": {
                            "Value": {
                                "OutputName": "URLs",
                                "OutputUUID": detect_link_uuid,
                                "Type": "ActionOutput",
                            },
                            "WFSerializationType": "WFTextTokenAttachment",
                        },
                    },
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.getitemfromlist",
                "WFWorkflowActionParameters": {
                    "UUID": first_item_uuid,
                    "WFInput": {
                        "Value": {
                            "OutputName": "URLs",
                            "OutputUUID": detect_link_uuid,
                            "Type": "ActionOutput",
                        },
                        "WFSerializationType": "WFTextTokenAttachment",
                    },
                    "WFItemSpecifier": "First Item",
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": cond_group_uuid,
                    "WFControlFlowMode": 1,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.gettext",
                "WFWorkflowActionParameters": {
                    "UUID": fallback_text_uuid,
                    "WFTextActionText": _token_string("", {"Type": "ExtensionInput"}),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": cond_group_uuid,
                    "UUID": cond_end_uuid,
                    "WFControlFlowMode": 2,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.urlencode",
                "WFWorkflowActionParameters": {
                    "UUID": urlencode_uuid,
                    "WFEncodeMode": "Encode",
                    "WFInput": _token_string(
                        "",
                        {
                            "OutputName": "If Result",
                            "OutputUUID": cond_end_uuid,
                            "Type": "ActionOutput",
                        },
                    ),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.openurl",
                "WFWorkflowActionParameters": {
                    "UUID": openurl_uuid,
                    "WFInput": _token_string(
                        "echobean://clip?url=",
                        {
                            "OutputName": "URL Encoded Text",
                            "OutputUUID": urlencode_uuid,
                            "Type": "ActionOutput",
                        },
                    ),
                },
            },
        ],
    }


def build_highlight_shortcut() -> dict:
    ask_uuid = _deterministic_uuid("echobean-highlight-ask")
    urlencode_uuid = _deterministic_uuid("echobean-highlight-urlencode")
    openurl_uuid = _deterministic_uuid("echobean-highlight-openurl")

    return {
        "WFWorkflowClientVersion": "2612.0.4",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 4292093695,
            "WFWorkflowIconGlyphNumber": 59843,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [
            "NCWidget",
        ],
        "WFWorkflowActions": [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.ask",
                "WFWorkflowActionParameters": {
                    "UUID": ask_uuid,
                    "WFAskActionDefaultAnswer": "",
                    "WFAskActionPrompt": "输入高光灵感备注（留空可直接打标）",
                    "WFInputType": "Text",
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.urlencode",
                "WFWorkflowActionParameters": {
                    "UUID": urlencode_uuid,
                    "WFEncodeMode": "Encode",
                    "WFInput": _token_string(
                        "",
                        {
                            "OutputName": "Provided Input",
                            "OutputUUID": ask_uuid,
                            "Type": "ActionOutput",
                        },
                    ),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.openurl",
                "WFWorkflowActionParameters": {
                    "UUID": openurl_uuid,
                    "WFInput": _token_string(
                        "echobean://highlight?note=",
                        {
                            "OutputName": "URL Encoded Text",
                            "OutputUUID": urlencode_uuid,
                            "Type": "ActionOutput",
                        },
                    ),
                },
            },
        ],
    }


def build_voicememo_inbox_shortcut() -> dict:
    save_uuid = _deterministic_uuid("echobean-voicememo-inbox-save")

    return {
        "WFWorkflowClientVersion": "2612.0.4",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 4274264319,
            "WFWorkflowIconGlyphNumber": 59761,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": [
            "WFAVAssetContentItem",
            "WFAudioContentItem",
            "WFGenericFileContentItem",
        ],
        "WFWorkflowNoInputBehavior": {
            "Name": "WFWorkflowNoInputBehaviorAskForInput",
            "Parameters": {
                "ItemClass": "WFGenericFileContentItem",
                "Prompt": "选择要同步到 Echooooo Mac 的语音备忘录或音频文件",
            },
        },
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [
            "ActionExtension",
            "NCWidget",
        ],
        "WFWorkflowActions": [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.documentpicker.save",
                "WFWorkflowActionParameters": {
                    "UUID": save_uuid,
                    "WFAskWhereToSave": False,
                    "WFFileDestinationPath": "Echooooo Inbox",
                    "WFInput": {
                        "Value": {"Type": "ExtensionInput"},
                        "WFSerializationType": "WFTextTokenAttachment",
                    },
                },
            }
        ],
    }


def write_shortcut_files(output_dir: pathlib.Path = SHORTCUTS_DIR) -> list[pathlib.Path]:
    output_dir.mkdir(parents=True, exist_ok=True)
    outputs = [
        (output_dir / "Echooooo_Clip.shortcut", build_clip_shortcut()),
        (output_dir / "Echooooo_Highlight.shortcut", build_highlight_shortcut()),
        (output_dir / "Echooooo_VoiceMemo_Inbox.shortcut", build_voicememo_inbox_shortcut()),
    ]
    written: list[pathlib.Path] = []
    for path, workflow in outputs:
        with path.open("wb") as fh:
            plistlib.dump(workflow, fh, fmt=plistlib.FMT_BINARY, sort_keys=True)
        written.append(path)
    return written


def main() -> int:
    written = write_shortcut_files()
    for p in written:
        print(f"Generated {p.name} ({p.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
