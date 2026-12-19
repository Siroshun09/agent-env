---
name: find-local-llm
description: Lists new local LLMs (GGUF on Hugging Face) and whether each can run on this PC's llama.cpp. Run on the PC itself.
disable-model-invocation: true
model: haiku
allowed-tools: Bash("${CLAUDE_SKILL_DIR}/scan.sh")
---

Run `${CLAUDE_SKILL_DIR}/scan.sh` once. It reads this PC's GPU, memory, free disk and llama.cpp version, then prints two JSON objects: `environment` and `candidates`. Do not run any other command, search the web, or open the model pages.

If the script fails, show its error and stop. If `environment.gpu` is `none` or `llama_cpp` is `not installed`, say that this is not the PC with the local LLM and stop.

Reply in Japanese with only facts from the output. No recommendations, rankings or opinions about model quality.

1. One line for the environment: GPU, VRAM, memory, free disk, llama.cpp version.
2. A table of all candidates, in the order given, with these columns:
   - モデル: `id` as a link to `url`, with 「（使用中）」 when `in_use` is true
   - 公開日: `created`
   - 量子化・サイズ: `quant` and `size_gib` GB
   - 有効パラメータ: `active_params`, or 「-」 when null
   - ライセンス: `license`, or 「不明」 when null
   - 導入可否: the first rule below that matches, as written
     1. `fits` is `no`: 「不可（メモリ不足）」
     2. `disk_ok` is false and `in_use` is false: 「不可（ディスク不足）」
     3. `llama_cpp_supports` is false: 「llama.cpp の更新が必要」
     4. `fits` is `gpu`: 「可（GPU のみ）」
     5. `fits` is `gpu+ram` and `active_params` is not null: 「可（GPU＋メモリ、MoE）」
     6. `fits` is `gpu+ram`: 「可だが遅い（GPU＋メモリ）」
   - Append 「、アーキテクチャ未確認」 when `llama_cpp_supports` is `unknown`.
3. One closing line: 「判定はファイルの大きさだけによる目安です。コンテキスト長、速度、品質は確かめていません。」
