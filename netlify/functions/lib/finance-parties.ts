// The parties directory and payee-account routes behind /api/finance-admin (docs/finance/sessions/04-parties-and-payees.md).
// Rules live in scripts/lib/finance-parties.mjs (pure, tested); this file does the encrypting, reading and writing.
//
// What leaves the server: names, kinds and "ending 0123" to anyone with `finance` view. The full details leave only
// through `reveal`, which needs `verify-payee` AND the MFA step-up, and is written to fin_audit_log BEFORE the numbers
// are returned (if the log fails, nothing is returned). Nothing returns the ciphertext or the fingerprint.
import { randomUUID } from 'node:crypto';
import { requireStaff } from './staff-access';
import { stepUpIsValid } from './staff-admin-guard';
import { decryptFinanceText, encryptFinanceText, fingerprintFinanceText, MfaNotConfiguredError } from './staff-mfa-crypto';
import { mfaSummary, rest } from './staff-mfa-store';
import { capabilitiesForRole } from './staff-registry';
import { logFinanceAction } from './finance-audit';
import { deleteFinanceVoucher, getFinanceVoucher, putFinanceVoucher } from './finance-storage';
import {
  PARTY_KINDS,
  auditDetailIsSafe,
  canVerifyAccount,
  partyForResponse,
  planDetailsChange,
  sharedAccountFlags,
  validatePartyChange,
  validateParty,
  validatePayeeDetails,
  validateRetirement,
  validateVerification,
  validateMerge,
  foldMerged,
  validateEffectiveOn,
  findSimilarParties,
  todayIST,
} from '../../../scripts/lib/finance-parties.mjs';
import { fingerprintText } from '../../../scripts/lib/finance-party-import.mjs';
import { LEGAL_ENTITY_NAME } from '../../../src/data/site-facts';
import { postingStats, suggestChanges } from '../../../scripts/lib/finance-party-suggestions.mjs';
import { rowsAll } from './finance-ledger';
import { registeredNameOf } from './finance-vpa';
import { isGatewayName, isGatewayVpa, vpaIn } from '../../../scripts/lib/finance-vpa.mjs';
import { VOUCHER_MAX_BYTES, sniffVoucher } from '../../../scripts/lib/finance-requests.mjs';

type Json = Record<string, any>;
const ID = /^[\w-]{1,64}$/;

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
}
const fail = (error: string, status = 400, code?: string) => jsonResponse({ error, ...(code ? { code } : {}) }, status);

async function readBody(req: Request): Promise<Json | null> {
  try {
    const body = await req.json();
    return body && typeof body === 'object' ? (body as Json) : null;
  } catch {
    return null;
  }
}

// The live parties whose name would duplicate `name` (same name ignoring case, spacing, punctuation and "Pvt Ltd").
// The whole directory is a few hundred rows, so it is compared here rather than in SQL; 1000 is PostgREST's page cap.
async function similarParties(entity: string, name: string) {
  const all = await rows(`/fin_parties?entity_id=eq.${entity}&active=eq.true&select=id,name,kind,active,merged_into&limit=1000`);
  return findSimilarParties(name, all);
}

const rows = async (path: string): Promise<Json[]> => (await (await rest(path)).json()) as Json[];

// The audit detail is checked before it is written: a number or UPI id in it is a bug, and the write is refused.
async function audit(actorId: string, entityId: string, action: string, target: string, detail?: Json) {
  if (!auditDetailIsSafe(detail ?? null)) throw new Error('refusing to write sensitive data to the audit log');
  await logFinanceAction({ actorId, entityId, action, target, detail });
}

async function entityId(): Promise<string> {
  const e = await rows('/fin_entities?select=id&order=created_at.asc&limit=1');
  if (!e[0]) throw new Error('no entity');
  return e[0].id as string;
}

const ACCOUNT_COLUMNS = 'id,party_id,method,last4,status,fingerprint,created_by,created_at,verified_at,verified_by,verification_method,verification_note,valid_from,retired_on,has_ifsc,reviewed_at';

// verified_name exists once migration 0094 is applied; until then it is simply not read, so the page keeps working.
const accountRows = (filter: string) =>
  rows(`/fin_party_accounts?${filter}select=${ACCOUNT_COLUMNS},verified_name&order=created_at.asc`).catch(() => rows(`/fin_party_accounts?${filter}select=${ACCOUNT_COLUMNS}&order=created_at.asc`));

// How many files of each kind are attached to each account (counts only, never the files). Empty until 0094 is applied.
async function evidenceCounts(): Promise<Map<string, { payment: number; name_check: number; other: number }>> {
  const counts = new Map<string, { payment: number; name_check: number; other: number }>();
  try {
    for (const f of await rows('/fin_party_account_files?select=account_id,kind&limit=10000')) {
      const c = counts.get(f.account_id) ?? { payment: 0, name_check: 0, other: 0 };
      c[f.kind as 'payment' | 'name_check' | 'other'] += 1;
      counts.set(f.account_id, c);
    }
  } catch {
    // table not there yet
  }
  return counts;
}

// Encrypts and stores new details as an unverified row. `existing` are the party's current account rows.
async function addAccount(partyId: string, entity: string, actorId: string, payee: Json, existing: Json[], effectiveOn: string | null = null) {
  const checked = validatePayeeDetails(payee);
  if (checked.error || !checked.details) return { error: (checked.error ?? 'Enter the details.') as string };
  const details = checked.details;
  const fingerprint = fingerprintFinanceText(fingerprintText(details));
  const sameDetails = (row: Json) => {
    if (!row.details_enc) return true;
    const old = JSON.parse(decryptFinanceText(row.details_enc));
    return old.account === details.account && (old.ifsc ?? '') === (details.ifsc ?? '') && old.upi === details.upi;
  };
  const plan: Json = planDetailsChange(existing, details.method, fingerprint, sameDetails, effectiveOn);
  if (plan.action === 'unchanged') return { unchanged: true as const };
  const retireIds: string[] = plan.retireIds ?? [];
  // Supersede first: if the insert then fails, the party is left with no usable account (safe), never two.
  if (plan.supersedeIds.length) {
    await rest(`/fin_party_accounts?id=in.(${plan.supersedeIds.join(',')})`, {
      method: 'PATCH',
      body: JSON.stringify({ status: 'superseded', superseded_at: new Date().toISOString() }),
    });
  }
  // With an effective date the old account stays payable until that day (it is retired from it); the new one starts then.
  if (retireIds.length) {
    await rest(`/fin_party_accounts?id=in.(${retireIds.join(',')})`, {
      method: 'PATCH',
      body: JSON.stringify({ retired_on: effectiveOn, retired_at: new Date().toISOString(), retired_by: actorId, retire_reason: `Replaced by new details from ${effectiveOn}` }),
    });
  }
  const res = await rest('/fin_party_accounts', {
    method: 'POST',
    headers: { Prefer: 'return=representation' },
    body: JSON.stringify({
      entity_id: entity,
      party_id: partyId,
      has_ifsc: details.method === 'bank' ? Boolean(details.ifsc) : true,
      ifsc: details.method === 'bank' && details.ifsc ? details.ifsc : null, // plain: an IFSC names a bank branch, only the account number is secret (migration 0111)
      valid_from: plan.validFrom ?? null,
      method: details.method,
      details_enc: encryptFinanceText(JSON.stringify(details)),
      last4: checked.last4,
      fingerprint,
      created_by: actorId,
    }),
  });
  const [created] = (await res.json()) as Json[];
  return { created, superseded: plan.supersedeIds.length as number, retiring: retireIds.length, method: details.method as string };
}

function serverError(err: unknown, what: string): Response {
  if (err instanceof MfaNotConfiguredError) return jsonResponse({ error: 'Payee storage is not configured yet (STAFF_MFA_KEY).' }, 500);
  console.error(`[finance-admin] ${what} failed`, err);
  return jsonResponse({ error: 'Server error' }, 500);
}

const KIND_WORDS: Record<string, string> = { member: 'Member', vendor: 'Vendor', employee: 'Employee', customer: 'Customer', bank: 'Bank', government: 'Government', director: 'Director', other: 'Other' };

// Posted allocations per party (see postingStats). Read in pages: PostgREST returns at most 1000 rows at a time.
async function partyStats(canonicalOf: Map<string, string>) {
  const [allocations, lines, categories] = await Promise.all([
    rowsAll('/fin_allocations?select=bank_line_id,party_id,category_id,amount_paise&posted_at=not.is.null&reverses_allocation_id=is.null&party_id=not.is.null&order=id.asc'),
    rowsAll('/fin_bank_lines?select=id,tran_date,direction&order=id.asc'),
    rows('/fin_categories?select=id,name,type&limit=1000'),
  ]);
  return postingStats(allocations, lines, categories, canonicalOf) as Map<string, Json>;
}

// ---------------------------------------------------------------- list
export async function listParties(req: Request): Promise<Response> {
  const auth = await requireStaff(req, 'finance', 'view');
  if (!auth.ok) return fail(auth.error, auth.status);
  const { staff } = auth;
  try {
    const q = (new URL(req.url).searchParams.get('q') ?? '').replace(/[*,()%]/g, ' ').trim().slice(0, 60).toLowerCase();
    // Every party is read so that a party merged into another folds into it, whatever the search text matches.
    // former_since exists once migration 0085 is applied; until then it is simply not read.
    const allParties = await rows('/fin_parties?select=id,name,kind,active,household_id,merged_into,former_since&order=name.asc').catch(() => rows('/fin_parties?select=id,name,kind,active,household_id,merged_into&order=name.asc'));
    const accounts = await accountRows('');
    const evidence = await evidenceCounts();
    const { visible, accountsOf, mergedCount, canonicalOf } = foldMerged(allParties, accounts);
    const flags = sharedAccountFlags(accounts, canonicalOf);
    // Who verified what: names for the verifiers' ids (a name, never an email).
    const verifierIds = [...new Set(accounts.map((a) => a.verified_by as string).filter(Boolean))];
    const names = new Map<string, string>();
    if (verifierIds.length) {
      for (const u of await rows(`/staff_users?id=in.(${verifierIds.join(',')})&select=id,name`)) if (u.name) names.set(u.id as string, u.name as string);
    }
    const capabilities = capabilitiesForRole('finance', staff.role) as string[];
    const canVerify = capabilities.includes('verify-payee');
    let me: Json | null = null;
    if (canVerify) {
      const mfa = await mfaSummary(staff.id);
      me = { id: staff.id, ready: mfa.ready, hasPasskey: mfa.passkey, stepUpValid: stepUpIsValid(req, staff.id) };
    }
    // What the books say about each party (last paid, total paid, the usual category). A failure here only blanks those columns.
    const stats = (await partyStats(canonicalOf).catch((err) => {
      console.error('[finance-admin] party stats failed', err);
      return new Map<string, Json>();
    })) as Map<string, Json>;
    const everyone = visible.map((p: Json) => ({ ...partyForResponse(p, accountsOf(p.id), flags, todayIST(), mergedCount(p.id), names, evidence), stats: stats.get(p.id) ?? null }));
    // Suggested changes are worked out over the whole directory, whatever the search text is.
    const suggestions = suggestChanges(
      everyone.map((p: Json) => ({ id: p.id, name: p.name, kind: p.kind, active: p.active, householdId: p.householdId, accounts: p.accounts.map((a: Json) => ({ verifiedName: a.verification?.name ?? null })), stats: p.stats })),
      { kindLabels: KIND_WORDS, selfNames: [LEGAL_ENTITY_NAME] },
    );
    const shown = everyone
      // The label, or a name a bank showed for one of the party's accounts ("milk" finds the label, a surname finds the bank's name).
      .filter((p: Json) => !q || p.name.toLowerCase().includes(q) || p.accounts.some((a: Json) => String(a.verification?.name ?? '').toLowerCase().includes(q)))
      .map(({ stats: s, ...p }: Json) => ({ ...p, lastPaid: s?.lastPaid ?? null, paidPaise: s?.paidPaise ?? 0, lastReceived: s?.lastReceived ?? null, receivedPaise: s?.receivedPaise ?? 0, lines: s?.lines ?? 0, postings: s?.postings ?? 0, usualCategory: s?.categoryName ?? null, usualDirection: s?.direction ?? null }));
    return jsonResponse({
      kinds: PARTY_KINDS,
      canEdit: capabilities.includes('allocate'),
      canVerify,
      me,
      parties: shown,
      suggestions,
      needsReviewCount: shown.filter((p: Json) => p.needsReview).length,
    });
  } catch (err) {
    return serverError(err, 'list parties');
  }
}

// The UPI ID behind a ledger line, when it is safe to attach to a new party: the line's UPI row carries an ID, Razorpay has named it (a live answer
// is kept), and it is not a payment gateway's. Otherwise null, and the party is simply added without an ID.
async function upiIdOfLine(bankLineId: string): Promise<string | null> {
  try {
    const [u] = await rows(`/fin_upi_lines?bank_line_id=eq.${bankLineId}&select=counterparty&limit=1`);
    const vpa = vpaIn(u?.counterparty as string | null | undefined);
    if (!vpa || isGatewayVpa(vpa)) return null;
    const [named] = await rows(`/fin_vpa_names?vpa=eq.${encodeURIComponent(vpa)}&key_mode=eq.live&success=eq.true&select=name&limit=1`);
    return named && !isGatewayName(named.name as string) ? vpa : null;
  } catch {
    return null;
  }
}

// -------------------------------------------------------------- create
export async function createParty(req: Request): Promise<Response> {
  const auth = await requireStaff(req, 'finance', 'allocate');
  if (!auth.ok) return fail(auth.error, auth.status);
  const { staff } = auth;
  const body = await readBody(req);
  if (!body) return fail('Send the party as JSON.');
  // From the ledger: "attach the UPI ID of this line". The page does not hold the ID (it may not be allowed to see it), so the server finds it.
  if (typeof body.attachUpiOfLine === 'string' && ID.test(body.attachUpiOfLine) && (body.payee === undefined || body.payee === null)) {
    const upi = await upiIdOfLine(body.attachUpiOfLine);
    if (upi) body.payee = { method: 'upi', upi };
  }
  const checked = validateParty(body);
  if (checked.error || !checked.party) return fail(checked.error ?? 'Enter the party.');
  // Validate the payee before writing anything, so a bad number leaves no half-made party.
  if (body.payee !== undefined && body.payee !== null) {
    const p = validatePayeeDetails(body.payee);
    if (p.error) return fail(p.error);
  }
  try {
    let householdId: string | null = null;
    if (body.householdId !== undefined && body.householdId !== null) {
      if (checked.party.kind !== 'member' || typeof body.householdId !== 'string' || !ID.test(body.householdId)) return fail('Only a member can be linked to a household.');
      const h = await rows(`/member_households?id=eq.${body.householdId}&select=id`);
      if (!h[0]) return fail('That household does not exist.');
      householdId = body.householdId;
    }
    const entity = await entityId();
    // A warning, not a wall: two real people can share a name, so the page offers the existing payee and "Add anyway".
    if (body.confirmDuplicate !== true) {
      const matches = await similarParties(entity, checked.party.name);
      if (matches.length) return jsonResponse({ error: 'There is already a payee with that name.', code: 'DUPLICATE_NAME', matches }, 409);
    }
    const res = await rest('/fin_parties', {
      method: 'POST',
      headers: { Prefer: 'return=representation' },
      body: JSON.stringify({ entity_id: entity, ...checked.party, household_id: householdId, created_by: staff.id }),
    });
    const [party] = (await res.json()) as Json[];
    let added: Awaited<ReturnType<typeof addAccount>> | null = null;
    if (body.payee) added = await addAccount(party.id, entity, staff.id, body.payee, []);
    await audit(staff.id, entity, 'finance.party_created', party.id, { kind: party.kind, linkedHousehold: Boolean(householdId), withPayee: Boolean(body.payee) });
    if (added && 'created' in added && added.created) await audit(staff.id, entity, 'finance.payee_added', added.created.id, { partyId: party.id, method: added.method });
    const accounts = await accountRows(`party_id=eq.${party.id}&`);
    return jsonResponse({ party: partyForResponse(party, accounts, new Map()) }, 201);
  } catch (err) {
    return serverError(err, 'create party');
  }
}

// The UPI page's reviewed add (finance-upi-view.ts). The person is added to the register with the UPI ID as an UNVERIFIED payment detail, so a
// second admin verifies it; nothing is verified here. An exact twin of the name is refused (the page then offers it as a match instead).
export async function addUpiParty(actorId: string, item: { name: string; kind: string; upi: string | null }): Promise<{ partyId: string } | { error: string }> {
  const checked = validateParty({ name: item.name, kind: item.kind });
  if (checked.error || !checked.party) return { error: checked.error ?? 'Enter the party.' };
  const entity = await entityId();
  const twins = await similarParties(entity, checked.party.name);
  if (twins.length) return { error: 'There is already a party with that name.' };
  const res = await rest('/fin_parties', {
    method: 'POST',
    headers: { Prefer: 'return=representation' },
    body: JSON.stringify({ entity_id: entity, ...checked.party, household_id: null, created_by: actorId }),
  });
  const [party] = (await res.json()) as Json[];
  // A plain-name row (BHIM) has no UPI ID to attach; the party is added by name alone.
  const added = item.upi ? await addAccount(party.id, entity, actorId, { method: 'upi', upi: item.upi }, []) : null;
  await audit(actorId, entity, 'finance.party_created', party.id, { kind: party.kind, linkedHousehold: false, withPayee: Boolean(item.upi), from: 'upi' });
  if (added && 'created' in added && added.created) await audit(actorId, entity, 'finance.payee_added', added.created.id, { partyId: party.id, method: 'upi' });
  return { partyId: party.id as string };
}

// Adds a UPI ID to a party already in the register, as unverified details (a second admin verifies them).
export async function attachUpiToParty(actorId: string, partyId: string, upi: string): Promise<{ ok: true } | { error: string }> {
  if (!ID.test(partyId)) return { error: 'Not found' };
  const entity = await entityId();
  const [party] = await rows(`/fin_parties?id=eq.${partyId}&select=id,active,merged_into`);
  if (!party || !party.active || party.merged_into) return { error: 'That party is not in the register any more.' };
  const existing = await accountRows(`party_id=eq.${partyId}&`);
  const added = await addAccount(partyId, entity, actorId, { method: 'upi', upi }, existing);
  if ('error' in added && added.error) return { error: added.error };
  if ('created' in added && added.created) await audit(actorId, entity, 'finance.payee_added', added.created.id, { partyId, method: 'upi', from: 'upi' });
  return { ok: true };
}

// A new vendor added by whoever raises payment requests (the farm manager, who has no `finance` access). Always a vendor, never
// linked to a household, and its account details start unverified: an approver verifies them before anything is paid.
export async function addVendor(req: Request): Promise<Response> {
  const own = await requireStaff(req, 'finance-requests', 'add-vendor');
  const auth = own.ok ? own : await requireStaff(req, 'finance', 'request');
  if (!auth.ok) return fail(auth.error, auth.status);
  const body = await readBody(req);
  if (!body) return fail('Send the vendor as JSON.');
  const checked = validateParty({ name: body.name, kind: 'vendor' });
  if (checked.error || !checked.party) return fail(checked.error ?? 'Enter the vendor.');
  if (body.payee !== undefined && body.payee !== null) {
    const p = validatePayeeDetails(body.payee);
    if (p.error) return fail(p.error);
  }
  try {
    const entity = await entityId();
    const same = await similarParties(entity, checked.party.name);
    if (same[0]) return jsonResponse({ error: 'There is already a payee with that name. Choose them from the list.', existingId: same[0].id }, 409);
    const res = await rest('/fin_parties', { method: 'POST', headers: { Prefer: 'return=representation' }, body: JSON.stringify({ entity_id: entity, ...checked.party, created_by: auth.staff.id }) });
    const [party] = (await res.json()) as Json[];
    let added: Awaited<ReturnType<typeof addAccount>> | null = null;
    if (body.payee) added = await addAccount(party.id, entity, auth.staff.id, body.payee, []);
    await audit(auth.staff.id, entity, 'finance.party_created', party.id, { kind: 'vendor', linkedHousehold: false, withPayee: Boolean(body.payee), viaRequests: true });
    if (added && 'created' in added && added.created) await audit(auth.staff.id, entity, 'finance.payee_added', added.created.id, { partyId: party.id, method: added.method });
    return jsonResponse({ id: party.id, name: party.name, account: body.payee ? 'unverified' : 'none' }, 201);
  } catch (err) {
    return serverError(err, 'add vendor');
  }
}

// -------------------------------------------------------------- update
export async function updateParty(req: Request, id: string): Promise<Response> {
  const auth = await requireStaff(req, 'finance', 'allocate');
  if (!auth.ok) return fail(auth.error, auth.status);
  const { staff } = auth;
  const body = await readBody(req);
  if (!body) return fail('Send the changes as JSON.');
  try {
    const [party] = await rows(`/fin_parties?id=eq.${id}&select=id,name,kind,active,household_id,person_id`);
    if (!party) return fail('Not found', 404);
    const change = validatePartyChange(party, body);
    if (change.error || !change.changed) return fail(change.error ?? 'Nothing to change.');
    if (!change.changed.length) return jsonResponse({ ok: true, changed: [] });
    // Same warning as adding a party: a name another live party already has, unless the page says "use it anyway". The party's
    // own other spellings do not count (fixing "TEST traders" to "Test Traders" is fine).
    if (change.patch.name && body.confirmDuplicate !== true) {
      const matches = (await similarParties(await entityId(), change.patch.name)).filter((m: { id: string }) => m.id !== id);
      if (matches.length) return jsonResponse({ error: 'There is already a payee with that name.', code: 'DUPLICATE_NAME', matches }, 409);
    }
    await rest(`/fin_parties?id=eq.${id}`, { method: 'PATCH', body: JSON.stringify({ ...change.patch, updated_at: new Date().toISOString() }) });
    await audit(staff.id, await entityId(), 'finance.party_updated', id, { changed: change.changed });
    return jsonResponse({ ok: true, changed: change.changed });
  } catch (err) {
    return serverError(err, 'update party');
  }
}

// ---------------------------------------------------- new/changed details
// Attach bank details to a party the way the Parties page does, for a caller that has already decided it may (a payroll approval). The new
// account is UNVERIFIED and records `actorId` as who entered it, so someone else must verify it. With `effectiveOn` the old account stays
// payable until that day and the new one starts on it. -> { accountId } | { unchanged } | { error }.
export async function attachPayeeDetails(partyId: string, actorId: string, payee: Json, effectiveOn: string | null): Promise<{ accountId: string; entityId: string } | { unchanged: true } | { error: string }> {
  const [party] = await rows(`/fin_parties?id=eq.${partyId}&select=id,merged_into`);
  if (!party || party.merged_into) return { error: 'That party is not in the register any more.' };
  const mergedIn = (await rows(`/fin_parties?merged_into=eq.${partyId}&select=id`)).map((p) => p.id as string);
  const existing = await rows(`/fin_party_accounts?party_id=in.(${[partyId, ...mergedIn].join(',')})&select=${ACCOUNT_COLUMNS},details_enc`);
  const entity = await entityId();
  const result = await addAccount(partyId, entity, actorId, payee, existing, effectiveOn);
  if ('error' in result) return { error: result.error ?? 'Enter the details.' };
  if ('unchanged' in result) return { unchanged: true };
  await audit(actorId, entity, 'finance.payee_changed', result.created.id, { partyId, method: result.method, superseded: result.superseded, retiring: result.retiring, ...(effectiveOn ? { effectiveOn } : {}) });
  return { accountId: result.created.id as string, entityId: entity };
}

// Record a file already in the private bucket as evidence on an account (kind 'other': a passbook or cheque photo). The key is reused, not copied.
export async function attachEvidenceFile(accountId: string, entity: string, uploadedBy: string, file: { key: string; mime: string; bytes: number }): Promise<void> {
  await rest('/fin_party_account_files', {
    method: 'POST',
    headers: { Prefer: 'return=minimal' },
    body: JSON.stringify({ id: randomUUID(), entity_id: entity, account_id: accountId, kind: 'other', r2_key: file.key, mime: file.mime, bytes: file.bytes, uploaded_by: uploadedBy }),
  });
}

export async function addPayeeAccount(req: Request, partyId: string): Promise<Response> {
  const body = await readBody(req);
  if (!body) return fail('Send the details as JSON.');
  // Changing an account on a date retires the old one on that date, which is a verifier's decision (verify-payee and the
  // step-up). Without a date the old details are replaced at once, which anyone who can enter details may do: that only
  // stops the old account being paid until the new one is verified.
  const dated = body.effectiveOn !== undefined && body.effectiveOn !== null && body.effectiveOn !== '';
  let actorId: string;
  let effectiveOn: string | null = null;
  if (dated) {
    const gate = await requireVerifier(req);
    if (!gate.staff) return gate.response;
    actorId = gate.staff.id;
    const checked = validateEffectiveOn(body.effectiveOn);
    if (checked.error || !checked.effectiveOn) return fail(checked.error ?? 'Enter the date as a real date.');
    effectiveOn = checked.effectiveOn;
  } else {
    const auth = await requireStaff(req, 'finance', 'allocate');
    if (!auth.ok) return fail(auth.error, auth.status);
    actorId = auth.staff.id;
  }
  try {
    const [party] = await rows(`/fin_parties?id=eq.${partyId}&select=id,merged_into`);
    if (!party) return fail('Not found', 404);
    if (party.merged_into) return fail('This party was merged into another. Add the details to the main party.');
    const mergedIn = (await rows(`/fin_parties?merged_into=eq.${partyId}&select=id`)).map((p) => p.id as string);
    const existing = await rows(`/fin_party_accounts?party_id=in.(${[partyId, ...mergedIn].join(',')})&select=${ACCOUNT_COLUMNS},details_enc`);
    const entity = await entityId();
    const result = await addAccount(partyId, entity, actorId, body, existing, effectiveOn);
    if ('error' in result) return fail(result.error ?? 'Enter the details.');
    if ('unchanged' in result) return jsonResponse({ unchanged: true });
    await audit(actorId, entity, 'finance.payee_changed', result.created.id, { partyId, method: result.method, superseded: result.superseded, retiring: result.retiring, ...(effectiveOn ? { effectiveOn } : {}) });
    return jsonResponse({ ok: true, status: 'unverified', superseded: result.superseded, retiring: result.retiring }, 201);
  } catch (err) {
    return serverError(err, 'add payee account');
  }
}

// ----------------------------------------- reveal and verify (step-up)
async function requireVerifier(req: Request) {
  const auth = await requireStaff(req, 'finance', 'verify-payee');
  if (!auth.ok) return { response: fail(auth.error, auth.status) };
  try {
    if (!stepUpIsValid(req, auth.staff.id)) return { response: fail('Verify a second factor first.', 403, 'STEP_UP_REQUIRED') };
  } catch (err) {
    return { response: serverError(err, 'step-up check') };
  }
  return { staff: auth.staff };
}

export async function revealPayeeAccount(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  try {
    const [account] = await rows(`/fin_party_accounts?id=eq.${accountId}&select=id,party_id,status,details_enc,entity_id`);
    if (!account) return fail('Not found', 404);
    // Logged first: if the log cannot be written, the numbers are not returned.
    await audit(staff.id, account.entity_id, 'finance.payee_revealed', account.id, { partyId: account.party_id });
    const details = JSON.parse(decryptFinanceText(account.details_enc));
    const [party] = await rows(`/fin_parties?id=eq.${account.party_id}&select=name`);
    return jsonResponse({ details, status: account.status, partyName: party?.name ?? null });
  } catch (err) {
    return serverError(err, 'reveal payee account');
  }
}

export async function verifyPayeeAccount(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  try {
    const [account] = await rows(`/fin_party_accounts?id=eq.${accountId}&select=id,party_id,method,status,created_by,created_at,entity_id,details_enc,retired_on`);
    if (!account) return fail('Not found', 404);
    if (account.status !== 'unverified') return fail('Only unverified details can be verified.');
    if (account.retired_on && account.retired_on <= todayIST()) return fail('This account is already retired and cannot be verified.');
    const stored = JSON.parse(decryptFinanceText(account.details_enc));
    if (stored.method === 'bank' && !stored.ifsc) return fail('These bank details have no IFSC code. Add it with "Add or change details" first.');
    // The person who entered the details may verify them unless they replace details that were already verified, which always takes a second person: so the payee's other accounts are read.
    const siblings = await rows(`/fin_party_accounts?party_id=eq.${account.party_id}&select=id,method,status,verified_at,retired_on,created_at`);
    const verdict = canVerifyAccount(account, staff.id, siblings);
    // 409, not 403: a 403 without a step-up code makes the admin pages show their "No access" screen, which is wrong for a rule about this one account.
    if (!verdict.ok) return fail(verdict.error ?? 'Not allowed.', 409);
    // How it was checked is recorded with who and when (the database refuses a verification without it).
    const how = validateVerification((await readBody(req)) ?? {}) as { error?: string; method?: string; note?: string | null; name?: string | null; evidence?: 'payment' | 'name_check' | null; lookup?: boolean };
    if (how.error || !how.method) return fail(how.error ?? 'Say how you checked these details.');
    // The Razorpay lookup is for a UPI ID, and the name it records is Razorpay's answer, never one typed or sent by the page.
    let bankName: string | null = how.name ?? null;
    if (how.lookup) {
      if (stored.method !== 'upi' || typeof stored.upi !== 'string') return fail('The Razorpay lookup is for a UPI ID only.');
      // A payment gateway's ID names the gateway, not a payee, so it verifies no one (and is not asked about: the call is billed).
      if (isGatewayVpa(stored.upi)) return fail('This UPI ID belongs to a payment gateway, so it cannot verify a payee. Check these details another way.', 409);
      const found = await registeredNameOf(stored.upi.trim().toLowerCase(), staff.id);
      if (found.name && isGatewayName(found.name)) return fail('This UPI ID belongs to a payment gateway, so it cannot verify a payee. Check these details another way.', 409);
      bankName = found.name ? found.name.slice(0, 120) : null;
      if (!bankName || bankName.length < 2) return fail(found.error ?? 'Razorpay gave no name for this UPI ID.', 409);
    }
    // A screenshot method needs its file attached to THIS account first (the database refuses it too).
    if (how.evidence) {
      const attached = await rows(`/fin_party_account_files?account_id=eq.${accountId}&kind=eq.${how.evidence}&select=id&limit=1`).catch(() => null);
      if (attached === null) return fail('Screenshots cannot be kept yet: migration 0094 has not been applied.', 503);
      if (!attached[0]) return fail(how.evidence === 'payment' ? 'Attach the transfer screenshot first.' : "Attach the bank's name-check screen first.");
    }
    await rest(`/fin_party_accounts?id=eq.${accountId}&status=eq.unverified`, {
      method: 'PATCH',
      body: JSON.stringify({ status: 'verified', verified_by: staff.id, verified_at: new Date().toISOString(), verification_method: how.method, verification_note: how.note, ...(bankName ? { verified_name: bankName } : {}) }),
    });
    // The method goes in the audit log; the free-text note stays on the row.
    await audit(staff.id, account.entity_id, 'finance.payee_verified', account.id, { partyId: account.party_id, method: how.method, ...(verdict.selfVerified ? { selfVerified: true } : {}) });
    return jsonResponse({ ok: true });
  } catch (err) {
    return serverError(err, 'verify payee account');
  }
}

// ---------------------------------------------------------- evidence files
// A screenshot attached to one account (verify-payee + the unlock, like verifying). The file goes to the private R2 bucket
// first, then the row, so a row never points at nothing; a failed row removes the orphan file. Files are never changed or
// removed (the database refuses), and are read back only through getEvidence.
const EVIDENCE_KINDS = ['payment', 'name_check', 'other'];
const EVIDENCE_MAX_PER_ACCOUNT = 6;
export async function addEvidence(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  let form: FormData;
  try {
    form = await req.formData();
  } catch {
    return fail('Send the file as a form upload.');
  }
  const file = form.get('file');
  if (!file || typeof file === 'string') return fail('Choose a file.');
  if (file.size > VOUCHER_MAX_BYTES) return fail('That file is too large. Take the screenshot again at a lower size.', 413);
  const kind = String(form.get('kind') ?? '');
  if (!EVIDENCE_KINDS.includes(kind)) return fail('Say what this file shows.');
  try {
    const [account] = await rows(`/fin_party_accounts?id=eq.${accountId}&select=id,party_id,status,entity_id`);
    if (!account) return fail('Not found', 404);
    if (account.status !== 'unverified') return fail('Files can only be attached before the details are verified.');
    const bytes = new Uint8Array(await file.arrayBuffer());
    const sniffed = sniffVoucher(bytes) as { mime: string; ext: string } | null;
    if (!sniffed) return fail('Attach a screenshot or photo (JPEG, PNG or WebP) or a PDF.');
    const have = await rows(`/fin_party_account_files?account_id=eq.${accountId}&select=id`).catch(() => null);
    if (have === null) return fail('Screenshots cannot be kept yet: migration 0094 has not been applied.', 503);
    if (have.length >= EVIDENCE_MAX_PER_ACCOUNT) return fail(`An account can hold ${EVIDENCE_MAX_PER_ACCOUNT} files.`);
    const fileId = randomUUID();
    const key = `finance/vouchers/${fileId}.${sniffed.ext}`;
    await putFinanceVoucher(key, bytes, sniffed.mime);
    try {
      await audit(staff.id, account.entity_id, 'finance.payee_evidence_added', account.id, { partyId: account.party_id, kind });
      await rest('/fin_party_account_files', {
        method: 'POST',
        headers: { Prefer: 'return=minimal' },
        body: JSON.stringify({ id: fileId, entity_id: account.entity_id, account_id: accountId, kind, r2_key: key, mime: sniffed.mime, bytes: bytes.length, uploaded_by: staff.id }),
      });
    } catch (err) {
      await deleteFinanceVoucher(key).catch(() => undefined);
      throw err;
    }
    return jsonResponse({ id: fileId, kind }, 201);
  } catch (err) {
    return serverError(err, 'add payee evidence');
  }
}

// The ids and kinds of an account's files, then each file through getEvidence (verify-payee + the unlock, logged).
export async function listEvidence(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  try {
    const files = await rows(`/fin_party_account_files?account_id=eq.${accountId}&select=id,kind,mime,created_at&order=created_at.asc`).catch(() => []);
    return jsonResponse({ files });
  } catch (err) {
    return serverError(err, 'list payee evidence');
  }
}

export async function getEvidence(req: Request, fileId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  try {
    const [f] = await rows(`/fin_party_account_files?id=eq.${fileId}&select=id,r2_key,mime,account_id,entity_id`);
    if (!f) return fail('Not found', 404);
    await audit(staff.id, f.entity_id, 'finance.payee_evidence_viewed', f.account_id, {});
    const bytes = await getFinanceVoucher(f.r2_key);
    if (!bytes) return fail('Not found', 404);
    return new Response(bytes as BodyInit, { headers: { 'content-type': f.mime, 'cache-control': 'private, no-store', 'content-disposition': 'inline', 'x-content-type-options': 'nosniff' } });
  } catch (err) {
    return serverError(err, 'get payee evidence');
  }
}

// Completes bank details that were loaded without an IFSC (the operator's lists have no IFSC column). The account number is
// read here on the server and never sent back; only the IFSC is typed. Details are never edited, so this is the usual
// change: a new unverified row and the old one superseded (kept), but ONLY that one account, with no date. The new row keeps
// the old row's creator (none, for a loaded row) because the account number is not new: who typed the IFSC is in the audit
// log, and the IFSC is checked against evidence when the account is verified. Verifier + step-up, like revealing.
export async function addMissingIfsc(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  const body = await readBody(req);
  try {
    const [account] = await rows(`/fin_party_accounts?id=eq.${accountId}&select=id,entity_id,party_id,method,status,details_enc,fingerprint,last4,created_by,valid_from,retired_on,has_ifsc`);
    if (!account) return fail('Not found', 404);
    if (account.method !== 'bank' || account.has_ifsc !== false) return fail('Only bank details that have no IFSC code yet can be completed.');
    if (account.status !== 'unverified') return fail('Only details that are not verified yet can be completed.');
    if (account.retired_on) return fail('These details are retiring. Add new details instead.');
    const old = JSON.parse(decryptFinanceText(account.details_enc));
    const checked = validatePayeeDetails({ method: 'bank', account: old.account, ifsc: body?.ifsc });
    if (checked.error || !checked.details) return fail(checked.error ?? 'Enter the IFSC code.');
    const details = checked.details;
    // Superseded first: if the insert then fails the payee is left without this account (safe), never with two.
    await rest(`/fin_party_accounts?id=eq.${account.id}&status=eq.unverified`, { method: 'PATCH', body: JSON.stringify({ status: 'superseded', superseded_at: new Date().toISOString() }) });
    await rest('/fin_party_accounts', {
      method: 'POST',
      body: JSON.stringify({
        entity_id: account.entity_id,
        party_id: account.party_id,
        method: 'bank',
        details_enc: encryptFinanceText(JSON.stringify(details)),
        last4: account.last4,
        fingerprint: account.fingerprint,
        has_ifsc: true,
        ifsc: details.ifsc,
        valid_from: account.valid_from ?? null,
        created_by: account.created_by ?? null,
      }),
    });
    await audit(staff.id, account.entity_id, 'finance.payee_ifsc_added', account.id, { partyId: account.party_id });
    return jsonResponse({ ok: true, status: 'unverified' }, 201);
  } catch (err) {
    return serverError(err, 'add missing IFSC');
  }
}

// Retire an account from a date, with a reason (verify-payee + step-up). From that day the account must not be paid
// (accountPayableOn). The free-text reason is kept on the row for the verifiers; the audit log gets the date only.
export async function retirePayeeAccount(req: Request, accountId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  const body = await readBody(req);
  if (!body) return fail('Send the date and reason as JSON.');
  try {
    const [account] = await rows(`/fin_party_accounts?id=eq.${accountId}&select=id,party_id,status,retired_on,entity_id`);
    if (!account) return fail('Not found', 404);
    const checked = validateRetirement(body, account);
    if (checked.error || !checked.retiredOn) return fail(checked.error ?? 'Enter the date.');
    await rest(`/fin_party_accounts?id=eq.${accountId}`, {
      method: 'PATCH',
      body: JSON.stringify({ retired_on: checked.retiredOn, retired_at: new Date().toISOString(), retired_by: staff.id, retire_reason: checked.reason }),
    });
    await audit(staff.id, account.entity_id, 'finance.payee_retired', account.id, { partyId: account.party_id, on: checked.retiredOn });
    return jsonResponse({ ok: true, retiredOn: checked.retiredOn });
  } catch (err) {
    return serverError(err, 'retire payee account');
  }
}

// "I looked, keeping both accounts is intended" (verify-payee + step-up). It holds until a NEWER account is added.
export async function reviewParty(req: Request, partyId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  try {
    const [party] = await rows(`/fin_parties?id=eq.${partyId}&select=id`);
    if (!party) return fail('Not found', 404);
    const live = await rows(`/fin_party_accounts?party_id=eq.${partyId}&status=neq.superseded&select=id,entity_id`);
    if (!live.length) return fail('This party has no payment details to review.');
    await rest(`/fin_party_accounts?party_id=eq.${partyId}&status=neq.superseded`, {
      method: 'PATCH',
      body: JSON.stringify({ reviewed_by: staff.id, reviewed_at: new Date().toISOString() }),
    });
    await audit(staff.id, live[0].entity_id, 'finance.party_reviewed', partyId, { accounts: live.length });
    return jsonResponse({ ok: true });
  } catch (err) {
    return serverError(err, 'review party');
  }
}

// Two parties that are really one payee (verify-payee + step-up). Nothing is moved or deleted: the duplicate is marked
// merged into the main party, whose view then holds both sets of accounts and is reviewed as one.
export async function mergeParty(req: Request, sourceId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  const body = await readBody(req);
  const intoId = typeof body?.into === 'string' ? body.into : '';
  if (!ID.test(intoId)) return fail('Choose the party to merge into.');
  try {
    const [source] = await rows(`/fin_parties?id=eq.${sourceId}&select=id,merged_into,household_id,entity_id`);
    const [target] = await rows(`/fin_parties?id=eq.${intoId}&select=id,merged_into`);
    if (!source || !target) return fail('Not found', 404);
    const mergedIn = await rows(`/fin_parties?merged_into=eq.${sourceId}&select=id`);
    const verdict = validateMerge(source, target, { sourceHasMergedIn: mergedIn.length > 0 });
    if (!verdict.ok) return fail(verdict.error ?? 'Cannot merge these.');
    const accounts = await rows(`/fin_party_accounts?party_id=eq.${sourceId}&select=id`);
    await rest(`/fin_parties?id=eq.${sourceId}`, { method: 'PATCH', body: JSON.stringify({ merged_into: intoId, updated_at: new Date().toISOString() }) });
    await audit(staff.id, source.entity_id, 'finance.party_merged', sourceId, { into: intoId, accounts: accounts.length });
    return jsonResponse({ ok: true });
  } catch (err) {
    return serverError(err, 'merge party');
  }
}

export async function unmergeParty(req: Request, sourceId: string): Promise<Response> {
  const gate = await requireVerifier(req);
  if (!gate.staff) return gate.response;
  const { staff } = gate;
  try {
    const [source] = await rows(`/fin_parties?id=eq.${sourceId}&select=id,merged_into,entity_id`);
    if (!source) return fail('Not found', 404);
    if (!source.merged_into) return fail('This party is not merged.');
    await rest(`/fin_parties?id=eq.${sourceId}`, { method: 'PATCH', body: JSON.stringify({ merged_into: null, updated_at: new Date().toISOString() }) });
    await audit(staff.id, source.entity_id, 'finance.party_unmerged', sourceId, { from: source.merged_into });
    return jsonResponse({ ok: true });
  } catch (err) {
    return serverError(err, 'unmerge party');
  }
}

export const PARTY_ID = ID;
