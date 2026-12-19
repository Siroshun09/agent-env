---
name: find-local-llm
description: Lists new local LLMs (GGUF on Hugging Face) and whether each can run on this PC's llama.cpp. Run on the PC itself.
disable-model-invocation: true
model: haiku
allowed-tools: Bash("${CLAUDE_SKILL_DIR}/scan.sh")
---

Run `${CLAUDE_SKILL_DIR}/scan.sh` once and reply with its standard output exactly as printed, with nothing added or changed. If it fails, show its error output instead. Do not run any other command.
