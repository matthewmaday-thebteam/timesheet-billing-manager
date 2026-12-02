// =============================================================================
// sync-clickup-timesheets: which users to fetch, and whose rows cleanup may touch
// =============================================================================
// Incident 2026-12-01/02: people removed from the ClickUp workspace dropped out
// of GET /team, so their entries were no longer fetched and the stale-row
// cleanup deleted their real worked time. Two rules fix that:
//
//   1. Fetch current members PLUS former members: anyone with rollup rows for
//      this workspace in a lookback window. ClickUp still returns a removed
//      user's entries when asked with assignee=<id>.
//   2. Cleanup is limited to CURRENT team members whose time_entries request
//      succeeded in THIS run (HTTP 200 and a parsed `data` array). Former
//      members are upsert-only: their rows are restored/updated, never deleted
//      (a removed user's response cannot be trusted to be complete). A user who
//      was not asked for, or whose request failed, keeps every row.
//
// Pure module (no Deno/Supabase imports) so it can be unit-tested with a fake
// fetch. See userFetch.test.ts.
// =============================================================================

/** Days before the sync range start in which earlier rollup rows mark someone as a (former) member. */
export const FORMER_MEMBER_LOOKBACK_DAYS = 120;

/** Safety cap for the paginated distinct-user scan (pages, not rows). */
const MAX_USER_SCAN_PAGES = 500;

const DAY_MS = 24 * 60 * 60 * 1000;

export interface FetchErrorRecord {
  type: string;
  step: string;
  message: string;
}

export type TimeEntry = Record<string, unknown>;

export interface TimeEntryFetchDeps {
  fetch: typeof fetch;
  apiBase: string;
  apiToken: string;
  teamId: string;
  rangeStartMs: number;
  rangeEndMs: number;
  /** Distinct user_ids with rollup rows for this workspace in the lookback window. May throw. */
  loadKnownUserIds: () => Promise<string[]>;
  log?: (message: string) => void;
}

export interface TimeEntryFetchResult {
  /** False when the team lookup failed, the team had no members, or every user fetch failed. */
  fetchComplete: boolean;
  entries: TimeEntry[];
  errors: FetchErrorRecord[];
  currentMemberIds: string[];
  /** Users with recent rollup rows who are no longer team members. */
  formerMemberIds: string[];
  /** Users (current and former) whose time_entries request returned 200 with a parsed `data` array in this run. */
  fetchedUserIds: string[];
  /** Current members fetched successfully in this run: the ONLY users cleanup may delete rows for. */
  cleanupUserIds: string[];
}

export type CleanupDecision =
  | { run: true; userIds: string[] }
  | { run: false; reason: 'fetch_incomplete' | 'upsert_error' | 'no_current_members_fetched' };

const errorMessage = (err: unknown, fallback: string): string =>
  err instanceof Error ? err.message : fallback;

/** YYYY-MM-DD window used to discover former members: [rangeStart - 120 days, rangeEnd]. */
export function formerMemberLookbackWindow(
  rangeStartDate: string,
  rangeEndDate: string,
): { from: string; to: string } {
  const start = new Date(`${rangeStartDate}T00:00:00.000Z`).getTime();
  if (Number.isNaN(start)) throw new Error(`Invalid range start date: ${rangeStartDate}`);
  const from = new Date(start - FORMER_MEMBER_LOOKBACK_DAYS * DAY_MS).toISOString().slice(0, 10);
  return { from, to: rangeEndDate };
}

/**
 * Pages through a row source until it returns an empty page. Advances by the
 * number of rows actually returned, so a server-side row cap smaller than the
 * requested page size cannot end the scan early.
 */
export async function collectDistinctUserIds(
  loadPage: (offset: number) => Promise<Array<{ user_id: string | null }>>,
): Promise<string[]> {
  const ids = new Set<string>();
  let offset = 0;
  for (let page = 0; page < MAX_USER_SCAN_PAGES; page++) {
    const rows = await loadPage(offset);
    if (rows.length === 0) return [...ids];
    for (const row of rows) {
      if (row.user_id) ids.add(row.user_id);
    }
    offset += rows.length;
  }
  throw new Error(`Distinct user scan exceeded ${MAX_USER_SCAN_PAGES} pages`);
}

/** Former members = known users that are not current members, deduplicated, in first-seen order. */
export function selectFormerMembers(currentMemberIds: string[], knownUserIds: string[]): string[] {
  const current = new Set(currentMemberIds);
  return [...new Set(knownUserIds.filter((id) => id && !current.has(id)))];
}

async function fetchCurrentMemberIds(deps: TimeEntryFetchDeps): Promise<string[]> {
  const response = await deps.fetch(`${deps.apiBase}/team`, {
    method: 'GET',
    headers: { 'Authorization': deps.apiToken },
  });
  if (!response.ok) {
    throw new Error(`ClickUp /team API returned ${response.status}: ${response.statusText}`);
  }
  const teamData = await response.json();
  const team = ((teamData?.teams ?? []) as Array<Record<string, unknown>>)
    .find((t) => t.id === deps.teamId);
  const members = (team?.members ?? []) as Array<Record<string, unknown>>;
  const ids = members
    .map((m) => (m.user as Record<string, unknown> | undefined)?.id)
    .filter((id) => id != null)
    .map((id) => String(id));
  return [...new Set(ids)];
}

/** One user's entries, or an error. Success requires HTTP 200 and a `data` array. */
async function fetchUserEntries(
  deps: TimeEntryFetchDeps,
  userId: string,
): Promise<{ ok: true; entries: TimeEntry[] } | { ok: false; error: FetchErrorRecord }> {
  const step = `time_entries_user_${userId}`;
  try {
    const url = `${deps.apiBase}/team/${deps.teamId}/time_entries` +
      `?start_date=${deps.rangeStartMs}&end_date=${deps.rangeEndMs}&assignee=${encodeURIComponent(userId)}`;
    const response = await deps.fetch(url, {
      method: 'GET',
      headers: { 'Authorization': deps.apiToken },
    });
    if (!response.ok) {
      return {
        ok: false,
        error: {
          type: 'member_fetch_error',
          step,
          message: `ClickUp time entries API returned ${response.status} for user ${userId}`,
        },
      };
    }
    const body = await response.json();
    if (!Array.isArray(body?.data)) {
      return {
        ok: false,
        error: {
          type: 'member_fetch_error',
          step,
          message: `ClickUp time entries API returned no data array for user ${userId}`,
        },
      };
    }
    return { ok: true, entries: body.data as TimeEntry[] };
  } catch (err) {
    return {
      ok: false,
      error: { type: 'member_fetch_error', step, message: errorMessage(err, `Unknown error for user ${userId}`) },
    };
  }
}

/**
 * Step 2 of the sync: resolve the user set (current ∪ former members) and fetch
 * each user's entries, recording exactly which users were fetched successfully.
 */
export async function fetchClickUpTimeEntries(deps: TimeEntryFetchDeps): Promise<TimeEntryFetchResult> {
  const log = deps.log ?? (() => {});
  const result: TimeEntryFetchResult = {
    fetchComplete: true,
    entries: [],
    errors: [],
    currentMemberIds: [],
    formerMemberIds: [],
    fetchedUserIds: [],
    cleanupUserIds: [],
  };

  // 2a: current team members. Any failure here aborts the run (no cleanup).
  try {
    result.currentMemberIds = await fetchCurrentMemberIds(deps);
  } catch (err) {
    result.fetchComplete = false;
    result.errors.push({ type: 'api_error', step: 'team_fetch', message: errorMessage(err, 'Unknown error fetching team') });
    return result;
  }
  log(`Found ${result.currentMemberIds.length} team members`);
  if (result.currentMemberIds.length === 0) {
    result.fetchComplete = false;
    result.errors.push({
      type: 'no_members',
      step: 'team_fetch',
      message: `No team members found for team ${deps.teamId}. Check CLICKUP_TEAM_ID.`,
    });
    return result;
  }

  // 2a': former members. Upsert-only, never in the cleanup set. Non-fatal: if
  // the lookup fails they are simply not fetched this run.
  try {
    result.formerMemberIds = selectFormerMembers(result.currentMemberIds, await deps.loadKnownUserIds());
  } catch (err) {
    result.errors.push({
      type: 'former_members_lookup_error',
      step: 'former_members_lookup',
      message: errorMessage(err, 'Unknown error loading former members'),
    });
  }
  log(`Added ${result.formerMemberIds.length} former members`);

  // 2b: entries per user (unchanged request shape: one assignee per request).
  const current = new Set(result.currentMemberIds);
  const userIds = [...result.currentMemberIds, ...result.formerMemberIds];
  for (const userId of userIds) {
    const outcome = await fetchUserEntries(deps, userId);
    if (outcome.ok) {
      result.entries.push(...outcome.entries);
      result.fetchedUserIds.push(userId);
      if (current.has(userId)) result.cleanupUserIds.push(userId);
      log(`User ${userId}: fetched ${outcome.entries.length} entries`);
    } else {
      result.errors.push(outcome.error);
    }
  }

  if (result.fetchedUserIds.length === 0) {
    result.fetchComplete = false;
  }
  return result;
}

/** Whether Step 5 cleanup may run, and for which users (current members fetched OK only). */
export function planCleanup(
  fetch: Pick<TimeEntryFetchResult, 'fetchComplete' | 'cleanupUserIds'>,
  upsertError: string | null,
): CleanupDecision {
  if (!fetch.fetchComplete) return { run: false, reason: 'fetch_incomplete' };
  if (upsertError) return { run: false, reason: 'upsert_error' };
  if (fetch.cleanupUserIds.length === 0) return { run: false, reason: 'no_current_members_fetched' };
  return { run: true, userIds: [...fetch.cleanupUserIds] };
}
