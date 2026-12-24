---
name: retro
description: >
  Audit a finished bendit-flow run and report the bendit-flow defects it exposed: read its session
  transcripts, find what broke, write one ranked report. The last stage of every task run, failed
  ones included; also use it for "retro", "post-mortem" or "what went wrong in that run".
disable-model-invocation: true
mode: subagent
allowed-tools: [Agent, Bash, Read, Write, Grep, Glob, Skill]
tier: deep
produces:
  - artifact: retro
protocols: []
scopes: []
references:
  audit-method:
    path: references/audit-method.md
    description: >-
      The auditor's whole method, from the safety rules through Step 0 to Step 4.
  transcript-schema:
    path: references/transcript-schema.md
    description: >-
      The transcript record shape and the queries written by hand. Read it when Step 1 or Step 2
      of the audit method needs a query the extractor does not answer.
  retro:
    path: scripts/retro.ts
    description: >-
      The script that extracts a run's transcripts into small files (extract) and prints cited
      transcript lines (cite).
---

# Retro

The retro audits **bendit-flow**, not the feature. The feature's code is evidence only: it shows
what a stage did or missed.

The retro writes one file, `.bendit-flow/RUN/artifacts/retro.md`, where RUN is the run's spec name.
Standalone, with a transcript path and no run, it writes `retro.md` in the current directory. The
reader builds bendit-flow and has never heard of the task, the repo, or the product.

Gather before Step 0:

- RUN, the extraction folder `.bendit-flow/RUN/retro`, and the report path. Standalone, the transcript
  path instead of RUN.
- The timezone, only when the user named one. Without it the extractor prints times in the
  machine's zone, and the report names that zone.
- The project repo: what `bendit-flow orchestrate get nodeRuns.create-workspace.output.workspaceDir
  --run RUN` prints, when that node ran.
- The PR URL: in what `bendit-flow orchestrate get nodeRuns.pr.output --run RUN` prints, when that
  node ran.

Run this skill's `retro` script as the `retro` reference, the way you were told to run a
skill's scripts.

Ask nobody anything: a missing input is noted in the report and the audit goes on without it.

When `retro.md` exists, finish the stage with the artifact
`{"type":"retro","name":"retro","path":"artifacts/retro.md"}` and the line `N major, M minor`
as the output. When the `retro` script could not run, finish with an error and its reason; the
node allows failure, so the run's status does not change.

## The method

The auditor's method is in [`references/audit-method.md`](references/audit-method.md): the safety
rules, the extraction, the detectors, the plan gate, the classification and the report format.
Read the whole file before anything else, then follow it from Step 0.

The method sends you to
[`references/transcript-schema.md`](references/transcript-schema.md) when a detector or a walk
needs a query written by hand.
