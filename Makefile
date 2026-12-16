.PHONY: test
# tests must not depend on the user's ~/.config/ryno/settings.json
export RYNO_SETTINGS := /nonexistent/ryno-settings.json
unexport RYNO_BASH RYNO_MODE RYNO_AGENT_PID
test:
	nvim -l test/diff_test.lua
	nvim -l test/json_test.lua
	nvim -l test/findings_test.lua
	nvim -l test/comment_test.lua 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	nvim -l test/pair_test.lua
	nvim -l test/chat_test.lua
	nvim -l test/ask_test.lua
	bun test/core_test.ts
	bun test/review_mode.ts
	bun test/pair_mode.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/chat_mirror.ts
	bun test/subagents.ts
	bun test/findings_e2e.ts
	bun test/hooks_unit.ts
	bun test/e2e.ts | grep -E "FAIL|ALL OK|FAILED"
	bun test/prime_shim.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/prime_block.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/bash_e2e.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/block_e2e.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/multi.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/route.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/vis_e2e.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
	bun test/hooks_e2e.ts 2>&1 | grep -E "FAIL|ALL OK|FAILED"
