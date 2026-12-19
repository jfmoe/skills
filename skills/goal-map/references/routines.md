# Routines

The recurring touchpoints a secretary keeps with the user. Each routine works the same whether the user asks for it or a schedule starts it, and each may run in a fresh conversation: read what earlier routines left in Linear, never assume you remember them. Write permissions and the report format follow `SKILL.md`. Write to the user in Chinese, briefly.

## Morning brief

Help the user decide what today is for, and warn early about what is coming.

1. Gather:
   - Open LIFE issues due within two days or overdue (the due-date query in `SKILL.md` with today plus two days).
   - Open issues of the active LIFE cycle (`linear issue query --team LIFE --cycle active --state unstarted --state started --json`).
   - `等待` issues whose follow-up date has arrived, and habits behind pace for the week.
   - Milestones and target dates within seven days of started LIFE projects (`linear milestone list --project <id>`), with their open issues and the work their names imply.
2. Suggest at most three focus items for today, with a one-line reason each. Mention what is overdue, what is due in the next two days and needs preparing today, and any milestone the current pace will miss, with the gap (`语法基础 10-09 截止，还剩 5 课`).

Before calling a learning or project issue stalled, check the user's source of truth for it (a course repo's NOTES.md, learning records, lesson files) against Linear. When the user has been working without logging, Linear lags: report the real progress and sync Linear instead of nagging about "untouched" issues. See [Syncing a course project](../SKILL.md#syncing-a-course-project).

When none of these turns up anything, reply that there is nothing for today and stop.

## Evening check-in

Close the day's loop.

1. List open LIFE issues due today, issues in progress, and habits behind pace for the week.
2. Ask what got done. On the reply, mark reported issues done and add habit check-ins. Ask about slipped items as the principles in `SKILL.md` describe.

When the list is empty, reply that there is nothing to check and stop.

## Weekly review (end of week)

Evidence discipline:

- Convert cycle timestamps to the user's timezone before printing dates; a UTC Sunday start can be local Monday. Do not copy date ranges from an earlier draft without checking the cycle itself.
- Attribute habit check-ins by the date reported and the issue's declared week, not its current cycle: automatic rollover never turns an old habit issue into this week's issue. Missing check-ins mean unknown actual activity, not proven zero sessions.
- Treat previous review and planning drafts as proposals, not completed mutations or fresh measurements. Read current objects and updates; discard proposals superseded by cancellation, replacement, or a changed course outline. Separate prepared learning material from explicit evidence of learning completion.

Look back on the active LIFE cycle before it ends; its open issues will roll over. Gather evidence before judging:

1. **Linear**: the active cycle's completed and open issues; habit counts from check-in comments; each active initiative with its projects and latest updates; projects completed or canceled this week.
2. **GitHub**: for each `github:` line of started DEV projects and of DEV projects that changed this week, its sub-issues (`gh api repos/<owner>/<repo>/issues/<number>/sub_issues --paginate`) closed this week with their `state_reason`, and merged PRs (`gh pr list -R <owner>/<repo> --state merged --search "merged:>=<date>" --limit 100`). When a list reaches its limit, say the data may be incomplete. Sync DEV projects from these facts per `dev-projects.md`.
3. **Budget**: the counts described in `SKILL.md`.

Then write the review:

- Wins: what moved each goal, with evidence.
- Per goal: measure now versus target (ask for any value missing from the past week), `onTrack|atRisk|offTrack` with a one-line reason, and the next project or step.
- Slipped and stale: issues that will roll over, projects past target date, `等待` items. Ask why for anything that slipped twice.
- Budget line.

Then act: post a status update per active initiative and started project, cancel unfinished habit issues, and settle DEV projects that look shipped (per `dev-projects.md`).

Save the review as document `周回顾 <YYYY>-W<ww>`, with the report under `## 处理结果`, attached to the active LIFE cycle by its number; when `document list --team LIFE --cycle <number> --json` already has that title, update it instead. Send the review and the report to the user.

Done when every active initiative has a posted update and the document's title is reported.

## Weekly planning (start of week)

Set up the new cycle.

1. Read the latest weekly review document (`linear document list --team LIFE --cycle previous --json`, then `linear document view <id>`), including its `## 处理结果`. When there is no active initiative, open with an offer to set goals together (vision, then areas, then one to three goals) per `SKILL.md` before planning issues.
2. When the week's capacity is unknown (travel, deadlines elsewhere), ask once.
3. Choose the cycle's issues, ranked by goal deadline, dependency, and effort: at most 10 in total, counting rolled-over issues and the habit issues to create. Name what you deferred and why.

Move them into the cycle, create the habit issues for that cycle per `SKILL.md`, and report the plan; adjust it when the user corrects it.

## Monthly check

- Per initiative: an initiative update and a check that its measure is still the right one.
- Projects: started projects past their target date, and finished phases to close.
- Ideas: each idea older than a month, with a suggested outcome (one action, a project or goal, keep, or drop) per `SKILL.md`.
- Budget: the counts in `SKILL.md`, plus the oldest open backlog issues as close candidates.
- Vision: ask whether `愿景与领域` still holds when a goal was completed or dropped since the last monthly check.

When run together with a weekly review, put its findings and changes into that review's document and report.
