# Automatic operational cutoff

The private `goya_private.attendance_cutoff_tick()` runs every minute through the named `goya-attendance-cutoff` pg_cron job. Each branch uses its own attendance rules and timezone, including archived branches with outstanding duty. A late run records the configured cutoff timestamp rather than execution time. Screens reflect the result on their existing refresh cycle.

The worker delegates to the branch-scoped `attendance_live_auto_close_stale_sessions(uuid)` under the existing non-bypass `goya_operations` role. The scheduler entry point is private and unavailable to public client roles. Staff status and stale check-in fallbacks use the same audited path. Expired checkout returns a committed successful auto-closure result instead of raising an exception that undoes the update.

Closures retain check-in provenance, mark checkout `Auto Day Close` and unverified for management review, append `AUTO_DAY_CLOSE` audit data, and recalculate day schedule/late metadata using the existing routine. Existing OT policy and formulas are unchanged. No row is deleted. Completed/manual checkout, future sessions, deleted records, deleted days and impossible cutoff-before-check-in timestamps are preserved. Original break choice and OT policy are retained.

Staff advisory locks precede session locks; the worker skips busy punches for its next minute. Repeated runs are idempotent. The release catches up eligible overdue sessions with transactional checks preserving original punch data, completed sessions, existing day policies and an audit for every new closure.

Validation: isolated production-schema PGlite fixture with synthetic staff/tokens; independent GOYA/Event cutoffs, exact boundary, delayed background closure, audit uniqueness, context restoration, split-shift gaps, manual checkout/verification and break choice, expired checkout commit, staff-status fallback, future/deleted/impossible preservation, private permissions, stable closed-session overtime. Existing overtime boundary test also passes. No real test account, email or notification is created.

Apply `database/attendance-cutoff.sql` as one database migration. Verify cron job active, successful job run, and each repaired session's cutoff and audit. Settings do not require a change; future cutoff edits are read automatically.
