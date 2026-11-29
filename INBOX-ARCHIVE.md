# Unread-first personal notifications

The bell opens **Unread**. Opening the panel does not mark notifications read. View details and Mark read affect that notification; Mark all as read uses the currently loaded snapshot watermark. An empty Unread view offers View all.

Tabs are Unread, All and Archived. All contains unarchived notifications, including old unread items. Each page is filtered on the server and returns 20 items, with explicit Load more and a stable watermark/cursor. Unread items are therefore found even when many newer read notifications exist.

Clear read moves read notifications to Archived, without deleting rows. It cannot archive unread notifications and does not touch later arrivals beyond its watermark. Read items also have an individual Archive action. Archived items offer Restore and Mark unread. Restore keeps the original read timestamp and gives the item 30 days in All; Mark unread restores it to Unread.

Only read notifications whose latest read/restore date is at least 30 days old are automatically archived by the existing inbox/reminder refresh. Unread notifications are never automatically archived. Archived records remain available indefinitely, retaining content, target, event key, creation date and deduplication history. Inventory, attendance, requests, documents and operational histories are unchanged.

Apply `database/private-inbox-archive.sql` once before publishing the client. It adds two nullable archive metadata fields and two private-table indexes. Existing authenticated personal-inbox/read functions remain compatible, with a 20-item preview and active-only list. New page/archive RPCs validate the private employee session and restrict every query/update to that employee. Private-table access is not granted to clients. Existing operational RPC ownership is retained.

Installation verifies counts/fingerprints of existing business rows, excluding only the new archive fields, and rolls back on differences. No automatic archive is run by the migration itself; normal inbox/reminder refresh applies the approved retention rule afterward. No DELETE or history purge is introduced.

Validation: full isolated production-schema tests for server pagination, old unread retention, 30-day auto-archive, restore grace, unchanged read timestamp, read-only bulk archive, new-arrival watermark, staff isolation/auth/validation and preserved original records. Mobile browser tests use real isolated PostgreSQL RPCs for default tab, 20/40/46 pagination, archive/restore/mark unread, details, empty View all, account switching and retry. Tests use synthetic staff/session data only.
