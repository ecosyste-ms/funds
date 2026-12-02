# Audit Log

The `project_allocation_events` table tracks all significant actions, state changes, and API responses for project allocations.

## Schema

- `project_allocation_id` (required)
- `fund_id` (required)
- `allocation_id` (required)
- `invitation_id` (optional)
- `event_type` (required)
- `status` (success, error, pending)
- `message` (text)
- `metadata` (JSON - stores API responses, timing, error details)

## Event Types

**Allocation events:** `payout_started`, `payout_osc_collective`, `payout_non_osc_collective`, `payout_proxy_collective`, `payout_expense_invite`, `payout_completed`, `payout_failed`, `payout_skipped`, `funding_rejected`, `funding_accepted`, `allocation_closed_unpaid`

**Payout attempt events:** `proxy_expense_attempt` and `payout_attempt` are written with status `pending` before a request that moves money or creates an expense, and block further payouts for their allocations until they close as `success` or `error`. Their reference (`funds_<kind>_<random hex>`, stored in the event's metadata) is sent to Open Collective with the request; it is a single search word so the reconciliation lookup can find it. Older proxy attempts use `funds-proxy-<event id>`, which the lookup cannot search, so those are left for manual reconciliation. `payout_reconciled` records each daily reconciliation outcome for a pending attempt, and `payout_reconcile_lookup` stores the Open Collective response it was based on.

**Invitation events:** `invitation_created`, `invitation_email_sent`, `invitation_accepted`, `invitation_rejected`, `expense_created`, `expense_email_sent`, `expense_email_failed`, `expense_approved`, `expense_unapproved`, `expense_deleted`, `expense_synced`, `expense_sync_failed`

## Admin View

`/admin/events` - Timeline of all events with filters for fund, event type, and status.

## Usage

Log events from ProjectAllocation:
```ruby
log_event('payout_started', status: 'success', message: 'Starting payout', metadata: { amount: 5000 })
```

Log events from Invitation:
```ruby
log_event('expense_synced', metadata: { old_status: 'DRAFT', new_status: 'APPROVED' })
```

Events are permanent and will not be deleted.
