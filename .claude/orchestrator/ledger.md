# Orchestration ledger

| Date | Ticket | Worker | Brief | Status |
|---|---|---|---|---|
| 2026-12-07 | FC-14 Sign in with Apple in ForgeAuth | herdr pane, Claude (Opus 5.5, auto mode); Claude over Codex because the work is flutter test/goldens-heavy and Codex's sandbox prompts on every flutter command | briefs/FC-14.md | returned 00:42; reviewed: accepted with 2 changes (swallow errors in `changes`; ASAuthorizationError 1000 → unknown), sent back; follow-up returned, checks re-run by orchestrator (format 0, analyze clean, 114 tests pass): accepted |
| 2026-12-07 | FC-15 Apple token revocation + server notifications | same herdr pane/worker as FC-14 (warm context on ForgeAuth and the deletion flow) | briefs/FC-15.md | returned 01:17; reviewed (migration grants, revoke ordering, wrong_user guard); checks re-run by orchestrator (flutter 121 pass, deno 32 pass, lint/fmt clean on new files): accepted |
