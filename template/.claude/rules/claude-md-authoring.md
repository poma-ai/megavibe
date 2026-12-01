---
paths:
  - "**/CLAUDE.md"
  - "**/CLAUDE.local.md"
  - "**/SKILL.md"
  - ".claude/skills/**/SKILL.md"
---

# CLAUDE.md authoring

Rules for writing or maintaining a project's `CLAUDE.md` or a skill (`SKILL.md`). Apply when editing either, when running `/init`, or when the user asks for documentation cleanup. The size rules below govern `CLAUDE.md`; "Writing for the agent" governs both.

## Index, not encyclopedia

`CLAUDE.md` is loaded **eagerly** — every byte enters context the moment a session opens, and stays through every tool call and compaction. Detail in CLAUDE.md is detail you pay for forever.

Push detail out to `README-<topic>.md` files. Those are read **lazily** — only when Claude follows a pointer — so they don't tax the always-on prompt budget.

### Extract into a README when

- Section runs >~30 lines
- Section describes a subsystem in depth (architecture, pipeline, file map)
- Section is a long table (file responsibilities, config matrix, artifact inventory)
- Section duplicates content already covered in another doc

### What stays in CLAUDE.md

- One-paragraph rules — "do this, not that"
- 1–2 footguns per topic — gotchas a contributor would miss without reading the README
- Bold pointers: **`README-<topic>.md`** at the end of each section that has detail elsewhere
- Project-wide invariants: licensing, security boundaries, contract guarantees

### Section pattern

```
## Topic name

Short rule (1–3 lines).

Two gotchas worth keeping in mind even without reading the README:
- Gotcha 1
- Gotcha 2

Full detail: **`README-topic.md`**.
```

## Operating discipline goes ABOVE architecture

Meta-rules about HOW to work the codebase (iteration, debugging, cache use, when not to re-run, expensive-operation discipline) come BEFORE architecture descriptions. Architecture is reference; operating rules are the entry point. New contributors and AI agents both need the working rules first.

If the project has expensive operations, long-running pipelines, or non-obvious iteration patterns, lead the file with those constraints — even before "Architecture".

## Don't duplicate the protocol

Generic rules (verification, `.agent/` writes, second opinions, doc hygiene, fallback chains) live in the megavibe protocol at `~/.claude/CLAUDE.md`. Project `CLAUDE.md` exists for **project-specific** conventions only.

If a rule would apply to any project, it belongs in the protocol, not here. When you find such a rule sitting in a project CLAUDE.md, propose lifting it to the protocol and stripping the project-level copy.

## Writing for the agent

Applies to every document an agent consumes: `CLAUDE.md`, a skill, a README reached by a pointer.

- **A pointer's wording decides when material loads.** A skill description or a CLAUDE.md line naming a doc is a trigger. Put the distinguishing word first, give one trigger per distinct case (synonyms are one case written twice) and cut what the body already says.
- **Two costs.** Eager text costs context on every turn. Each skill or file the user must remember to reach for costs attention. Pay the second only where human judgement matters.
- **Order by need.** In-file steps first, in-file reference second, a separate file behind a pointer last. Inline what every path needs and disclose what only some paths reach. Keep a concept's rules and caveats under one heading.
- **End each step on a checkable condition.** "Every modified file accounted for" holds; "understanding reached" invites stopping early. Sharpen the condition before adding a step.
- **One source of truth per meaning.** Do not restate what the environment already shows (scripts, config, `--help`). Keep what it cannot: the reason behind a choice, the unwritten convention, the gotcha.
- **Delete no-ops.** If the agent already does it by default, the sentence changes nothing. Test by running the document without it. Delete the whole sentence.
- **State the target behaviour.** A prohibition keeps the forbidden act in view. Use "never" for hard safety limits and say the wanted action everywhere else.
- **Prefer one established word over a sentence.** A term the model already knows ("tight loop", "red") compresses a repeated explanation.
