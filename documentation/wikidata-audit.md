# Reviewing the daily Wikidata audit

The **Audit Wikidata Relations** workflow runs daily at 05:00 UTC. Open a run's
**Summary** page to read its action list. You no longer need to open job logs or
download a CSV to find the people involved.

The report shows:

- Conflicting dates and relationships to investigate, with links to the people
  on the site and their Wikidata records.
- Suggested updates, showing the database value and the Wikidata suggestion,
  followed by commands to recheck and, after review, apply that category for that
  person.
- Missing children, with their names, dates and parent claims. The same child
  reported under multiple parents has one entry listing all those parents.
- Informational findings, including qualified non-biological relationships,
  separately from proposed corrections.
- Coverage, request limits and fetch failures. A partial audit is labelled
  explicitly; a failed audit produces a failure report and fails the workflow.

The `audit-results` artifact retains the full Markdown report, a standalone HTML
version you can open in a browser, structured JSON, CSV and the diagnostic log.
All findings are included, rather than just the first 50 CSV lines.

## Acting on a finding

Follow the links and check the source claims and their references first. A
Wikidata difference is a review prompt, not proof that the database is wrong.

Commands in the report run from the checkout root. Configure `SUCC_DB_PATH` or
`SUCC_DSN` for the database you intend to use. A typical recheck is:

```sh
perl -ISuccession/lib bin/audit_wikidata_relations --id 67 --no-time-filter --no-audit
```

`--no-time-filter` is essential for checking someone just audited by the daily
job; otherwise the default seven-day filter will skip them. `--no-audit` prevents
the recheck from updating timestamps. Neither this command nor the daily
workflow applies data fixes.

For supported fixes the report also gives an explicit `--auto CATEGORY --apply`
command. It targets one person and one category. Review all findings of that
category for that person before applying it.

Missing children need an additional decision about whether they belong in the
succession dataset and which parent branch to use. `CHILD_CREATE_FROM_WD` imports
**all** missing children of the selected person that have a unique database
parent, up to `--max-create`. It does not select a single child by Wikidata ID.
The importer can create incomplete stubs, so review dates, sex, titles, exclusions
and family order afterwards. Ambiguous parents require a manual choice.

After applying corrections, use the existing snapshot rebuild and database dump
process, then review the resulting data changes before committing:

```sh
bin/rebuild_succession --apply
bin/dump_db
git diff --stat
```

## Coverage and repeated findings

The daily job uses the existing audit-age filter and request cap. Different days
can cover different people. This is a report for one batch, not a persistent
backlog; a finding disappearing from the next day's report does not mean it was
fixed. The workflow does not automatically create issues or apply data fixes.

The daily audit still updates `last_audited_datetime` and commits those timestamps
as before. Report-only mode refers to data fixes, not these bookkeeping writes.
The report distinguishes people that reached the end of processing from fetch
attempts, and includes failed fetches and the reason for stopping early.

## Producing reports locally

```sh
bin/audit_wikidata_relations --no-audit --id 67 --no-time-filter \
  --report-json /tmp/audit.json > /tmp/audit.csv 2> /tmp/audit.log
bin/report_wikidata_audit --input /tmp/audit.json \
  --output /tmp/audit.md --html /tmp/audit.html
```

The JSON contains names and database values captured during that audit. Rendering
it makes no network requests and does not open or modify the database. The CSV
header is the first line of standard output; status messages go to standard
error, and all CSV fields are quoted when needed.

If the audit process fails, the workflow passes its outcome to the renderer.
Missing or invalid JSON also produces an explicit failure report and a nonzero
exit status, rather than a misleading zero-findings result.
