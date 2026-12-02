// Unit tests for userFetch.ts (no network, no database).
//   deno test --no-lock supabase/functions/sync-clickup-timesheets/userFetch.test.ts
import {
  assert,
  assertEquals,
  assertRejects,
  assertThrows,
} from 'https://deno.land/std@0.168.0/testing/asserts.ts';
import {
  collectDistinctUserIds,
  fetchClickUpTimeEntries,
  formerMemberLookbackWindow,
  planCleanup,
  selectFormerMembers,
  type TimeEntryFetchDeps,
} from './userFetch.ts';

const API = 'https://clickup.test/api/v2';
const TEAM = '90151498763';
// The five ClickUp users removed from the workspace on 2026-12-01/02.
const REMOVED = ['100639082', '100639076', '230631040', '100639078', '100639081'];

type UserBehaviour = 'ok' | 'empty' | 'http_500' | 'throw' | 'no_data_array';

interface FakeClickUp {
  team?: 'ok' | 'http_500' | 'throw';
  members: string[];
  users?: Record<string, UserBehaviour>;
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

/** Fake ClickUp API. Records every assignee requested. */
function fakeClickUp(spec: FakeClickUp) {
  const requestedAssignees: string[] = [];
  let teamCalls = 0;
  const fakeFetch = ((input: string | URL | Request) => {
    const url = new URL(typeof input === 'string' ? input : input instanceof URL ? input.href : input.url);
    if (url.pathname.endsWith('/team')) {
      teamCalls++;
      if (spec.team === 'throw') return Promise.reject(new Error('network down'));
      if (spec.team === 'http_500') return Promise.resolve(new Response('boom', { status: 500 }));
      return Promise.resolve(json({
        teams: [
          { id: 'other-team', members: [{ user: { id: 1 } }] },
          { id: TEAM, members: spec.members.map((id) => ({ user: { id: Number(id) } })) },
        ],
      }));
    }
    if (url.pathname.endsWith(`/team/${TEAM}/time_entries`)) {
      const assignee = url.searchParams.get('assignee')!;
      requestedAssignees.push(assignee);
      switch (spec.users?.[assignee] ?? 'ok') {
        case 'http_500': return Promise.resolve(new Response('err', { status: 500 }));
        case 'throw': return Promise.reject(new Error(`socket hang up for ${assignee}`));
        case 'no_data_array': return Promise.resolve(json({ err: 'weird' }));
        case 'empty': return Promise.resolve(json({ data: [] }));
        default: return Promise.resolve(json({ data: [{ id: `e-${assignee}`, user: { id: Number(assignee) } }] }));
      }
    }
    return Promise.resolve(new Response('not found', { status: 404 }));
  }) as typeof fetch;
  return { fakeFetch, requestedAssignees, teamCalls: () => teamCalls };
}

function deps(fakeFetch: typeof fetch, loadKnownUserIds: () => Promise<string[]>): TimeEntryFetchDeps {
  return { fetch: fakeFetch, apiBase: API, apiToken: 'tok', teamId: TEAM, rangeStartMs: 1, rangeEndMs: 2, loadKnownUserIds };
}

Deno.test('removed members with recent rollups are still fetched (upsert) but are NOT in the cleanup set', async () => {
  const current = ['11', '12', '13'];
  const api = fakeClickUp({ members: current });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve([...REMOVED, '12', '11'])));

  assertEquals(r.fetchComplete, true);
  assertEquals(r.currentMemberIds, current);
  assertEquals(r.formerMemberIds, REMOVED);
  assertEquals(api.requestedAssignees, [...current, ...REMOVED], 'one request per user, current first');
  assertEquals(r.fetchedUserIds, [...current, ...REMOVED]);
  assertEquals(r.entries.length, current.length + REMOVED.length);
  assert(r.entries.some((e) => e.id === 'e-100639082'), 'removed user entries are returned');
  assertEquals(r.cleanupUserIds, current, 'cleanup set = current members fetched OK');
  assertEquals(planCleanup(r, null), { run: true, userIds: current });
});

Deno.test('failed member fetches are excluded from the cleanup set; the rest still sync', async () => {
  const api = fakeClickUp({
    members: ['11', '12', '13', '14'],
    users: { '12': 'http_500', '13': 'throw', [REMOVED[0]]: 'no_data_array' },
  });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve([REMOVED[0], REMOVED[1]])));

  assertEquals(r.fetchComplete, true, 'partial failure keeps the run going (existing behaviour)');
  assertEquals(r.fetchedUserIds, ['11', '14', REMOVED[1]]);
  assertEquals(
    r.errors.map((e) => [e.type, e.step]),
    [
      ['member_fetch_error', 'time_entries_user_12'],
      ['member_fetch_error', 'time_entries_user_13'],
      ['member_fetch_error', `time_entries_user_${REMOVED[0]}`],
    ],
  );
  const plan = planCleanup(r, null);
  assertEquals(plan, { run: true, userIds: ['11', '14'] }, 'failed users and the former member are excluded');
  if (plan.run) {
    for (const keeps of ['12', '13', REMOVED[0], REMOVED[1]]) {
      assert(!plan.userIds.includes(keeps), `user ${keeps} must keep their rows`);
    }
  }
});

for (const team of ['http_500', 'throw'] as const) {
  Deno.test(`team fetch failure (${team}) => fetch incomplete, no user requests, no cleanup`, async () => {
    const api = fakeClickUp({ team, members: ['11'] });
    let lookups = 0;
    const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => { lookups++; return Promise.resolve(REMOVED); }));

    assertEquals(r.fetchComplete, false);
    assertEquals(api.requestedAssignees, []);
    assertEquals(lookups, 0, 'former-member lookup is not attempted');
    assertEquals(r.errors[0].type, 'api_error');
    assertEquals(r.errors[0].step, 'team_fetch');
    assertEquals(planCleanup(r, null), { run: false, reason: 'fetch_incomplete' });
  });
}

Deno.test('team with no members => fetch incomplete, no cleanup (existing behaviour)', async () => {
  const api = fakeClickUp({ members: [] });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve(REMOVED)));
  assertEquals(r.fetchComplete, false);
  assertEquals(r.errors[0].type, 'no_members');
  assertEquals(api.requestedAssignees, []);
  assertEquals(planCleanup(r, null), { run: false, reason: 'fetch_incomplete' });
});

Deno.test('every user fetch failing => fetch incomplete, no cleanup', async () => {
  const api = fakeClickUp({ members: ['11', '12'], users: { '11': 'http_500', '12': 'throw', [REMOVED[0]]: 'http_500' } });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve([REMOVED[0]])));
  assertEquals(r.fetchComplete, false);
  assertEquals(r.fetchedUserIds, []);
  assertEquals(planCleanup(r, null), { run: false, reason: 'fetch_incomplete' });
});

Deno.test('former-member lookup failure is non-fatal: current members sync, former members are not cleaned', async () => {
  const api = fakeClickUp({ members: ['11', '12'] });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.reject(new Error('db timeout'))));
  assertEquals(r.fetchComplete, true);
  assertEquals(r.formerMemberIds, []);
  assertEquals(r.fetchedUserIds, ['11', '12']);
  assertEquals(r.errors, [{ type: 'former_members_lookup_error', step: 'former_members_lookup', message: 'db timeout' }]);
  assertEquals(planCleanup(r, null), { run: true, userIds: ['11', '12'] });
});

Deno.test('former member whose fetch returns 200 with an empty data array keeps all rows', async () => {
  const api = fakeClickUp({ members: ['11', '12'], users: { [REMOVED[2]]: 'empty' } });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve([REMOVED[2]])));
  assertEquals(r.fetchComplete, true);
  assertEquals(r.formerMemberIds, [REMOVED[2]]);
  assert(r.fetchedUserIds.includes(REMOVED[2]), 'the request itself succeeded');
  assertEquals(r.cleanupUserIds, ['11', '12']);
  const plan = planCleanup(r, null);
  assertEquals(plan, { run: true, userIds: ['11', '12'] });
  if (plan.run) assert(!plan.userIds.includes(REMOVED[2]), 'former member id is absent from the cleanup list');
});

Deno.test('only former members fetched OK (every current member failed) => no cleanup at all', async () => {
  const api = fakeClickUp({ members: ['11', '12'], users: { '11': 'http_500', '12': 'throw' } });
  const r = await fetchClickUpTimeEntries(deps(api.fakeFetch, () => Promise.resolve([REMOVED[0]])));
  assertEquals(r.fetchComplete, true, 'former member data is still upserted');
  assertEquals(r.fetchedUserIds, [REMOVED[0]]);
  assertEquals(r.cleanupUserIds, []);
  assertEquals(planCleanup(r, null), { run: false, reason: 'no_current_members_fetched' });
});

Deno.test('upsert error => no cleanup (existing behaviour)', () => {
  assertEquals(planCleanup({ fetchComplete: true, cleanupUserIds: ['11'] }, 'batch failed'), {
    run: false,
    reason: 'upsert_error',
  });
  assertEquals(planCleanup({ fetchComplete: true, cleanupUserIds: [] }, null), {
    run: false,
    reason: 'no_current_members_fetched',
  });
});

Deno.test('selectFormerMembers drops current members, blanks and duplicates', () => {
  assertEquals(selectFormerMembers(['1', '2'], ['3', '1', '', '3', '4', '2']), ['3', '4']);
});

Deno.test('lookback window is range start minus 120 days through range end', () => {
  // Incident window: 2026-11-17 .. 2026-12-31
  assertEquals(formerMemberLookbackWindow('2026-11-17', '2026-12-31'), { from: '2026-07-20', to: '2026-12-31' });
  assertThrows(() => formerMemberLookbackWindow('not-a-date', '2026-12-31'));
});

Deno.test('collectDistinctUserIds pages until empty, even when the server caps pages below the requested size', async () => {
  const rows = [
    { user_id: 'a' }, { user_id: 'b' }, { user_id: null }, { user_id: 'a' }, { user_id: 'c' },
  ];
  const offsets: number[] = [];
  const ids = await collectDistinctUserIds((offset) => {
    offsets.push(offset);
    return Promise.resolve(rows.slice(offset, offset + 2)); // server returns at most 2 rows
  });
  assertEquals(ids, ['a', 'b', 'c']);
  assertEquals(offsets, [0, 2, 4, 5]);
});

Deno.test('collectDistinctUserIds propagates page errors', async () => {
  await assertRejects(() => collectDistinctUserIds(() => Promise.reject(new Error('boom'))), Error, 'boom');
});
