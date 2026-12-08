// Private recording-library metadata journal. Never stores authorization credentials.
const fields = ['recording_started_at', 'recording_ended_at', 'recording_duration_seconds'];
const keyFor = (id) => `recordingLifecycle:v1:${id.channelKey}`;
function validIdentity(id) {
    if (!id.installation || !id.ownerScope || !/^[A-Za-z0-9_-]{20,64}$/.test(id.channelKey))
        throw new Error('Invalid verified room identity');
}
function assertScope(entry, id) {
    if (entry.installation !== id.installation || entry.ownerScope !== id.ownerScope || entry.request.selector.channel_key !== id.channelKey)
        throw new Error('Lifecycle journal scope mismatch');
}
const object = (v) => !!v && typeof v === 'object' && !Array.isArray(v);
function utc(value) {
    if (typeof value !== 'string')
        throw new Error('Invalid UTC timestamp');
    const match = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))?(?:Z|\+00:00)$/.exec(value);
    if (!match)
        throw new Error('Invalid UTC timestamp');
    const parsed = Date.parse(`${match[1]}Z`);
    if (!Number.isFinite(parsed) || new Date(parsed).toISOString().slice(0, 19) !== match[1])
        throw new Error('Invalid UTC timestamp');
    return BigInt(parsed) * 1000n + BigInt((match[2] ?? '').padEnd(6, '0'));
}
/** Only accept the validated private /internal/room-runtime checkpoint, never raw Flutter or a public snapshot. */
export function buildRequest(id, snapshot) {
    validIdentity(id);
    if (!object(snapshot) || snapshot.channel_key !== id.channelKey)
        throw new Error('Lifecycle checkpoint room mismatch');
    if (snapshot.status !== 'ended' || snapshot.active_audio !== false)
        return null;
    const checkpoint = snapshot.frontend_recording_lifecycle;
    if (!object(checkpoint))
        throw new Error('Frontend lifecycle checkpoint unavailable');
    if (checkpoint.state === 'not_applicable' || checkpoint.state === 'not_provided')
        return null;
    if (!['pending', 'committed', 'auth_required', 'blocked'].includes(String(checkpoint.state)) || !object(checkpoint.request))
        throw new Error('Final lifecycle intent unavailable or invalid');
    const request = checkpoint.request;
    if (Object.keys(request).length !== 5 || request.schema_version !== 1 || request.operation_key !== `recording-finish:${id.channelKey}` || !object(request.selector) || Object.keys(request.selector).length !== 1 || request.selector.channel_key !== id.channelKey || !object(request.expected_values) || Object.keys(request.expected_values).length !== fields.length || !fields.every(k => request.expected_values[k] === null) || !object(request.payload_json))
        throw new Error('Unexpected lifecycle intent');
    const v = request.payload_json;
    if (Object.keys(v).length !== fields.length || !fields.every(k => Object.hasOwn(v, k)))
        throw new Error('Unexpected lifecycle fields');
    const start = utc(v.recording_started_at), end = utc(v.recording_ended_at), seconds = v.recording_duration_seconds;
    if (typeof seconds !== 'number' || !Number.isInteger(seconds) || seconds < 0 || seconds > 2147483647 || end < start || BigInt(seconds) * 1000000n > end - start)
        throw new Error('Invalid active recording duration');
    // Preserve the Python-normalized values exactly; the direct action may have
    // committed already even when its response was lost.
    return request;
}
/** Must finish successfully BEFORE destroying the source container. Never overwrite an intent. */
export async function retainLifecycle(storage, id, snapshot) {
    const request = buildRequest(id, snapshot);
    return storage.transaction(async (txn) => {
        const existing = await txn.get(keyFor(id));
        if (existing) {
            assertScope(existing, id);
            if (request && JSON.stringify(request) !== JSON.stringify(existing.request))
                throw new Error('Final lifecycle evidence changed; original request retained');
            return existing;
        }
        if (!request)
            return null;
        const checkpoint = snapshot.frontend_recording_lifecycle;
        const entry = { installation: id.installation, ownerScope: id.ownerScope, request, state: 'pending' };
        if (typeof checkpoint.http_status === 'number')
            entry.httpStatus = checkpoint.http_status;
        if (checkpoint.state === 'committed') {
            const receipt = verifiedReceipt({ status: checkpoint.receipt_status, operation_key: request.operation_key,
                changed: checkpoint.changed, updated_fields: checkpoint.updated_fields }, request);
            if (receipt) {
                entry.state = 'committed';
                entry.receipt = receipt;
            }
        }
        else if (checkpoint.state === 'blocked') {
            entry.state = 'blocked';
            entry.reason = 'explicit_rejection';
        }
        else if (checkpoint.state === 'auth_required') {
            entry.state = 'auth_required';
            entry.reason = 'authorization_unavailable';
        }
        await txn.put(keyFor(id), entry);
        return entry;
    });
}
export async function readLifecycle(storage, id) {
    validIdentity(id);
    const entry = await storage.get(keyFor(id));
    if (entry) assertScope(entry, id);
    return entry;
}
function verifiedReceipt(raw, request) {
    if (!object(raw) || (raw.status !== 'updated' && raw.status !== 'duplicate') || raw.operation_key !== request.operation_key || typeof raw.changed !== 'boolean' || !Array.isArray(raw.updated_fields))
        return null;
    const changed = raw.updated_fields;
    if (changed.some(k => !fields.includes(k)) || new Set(changed).size !== changed.length || changed.join(',') !== [...changed].sort().join(',') || raw.changed !== (changed.length > 0))
        return null;
    return { status: raw.status, operation_key: request.operation_key, changed: raw.changed, updated_fields: changed };
}
/** Studio authoritatively validates the owner/action grant on every attempt. Retry only with a fresh authenticated owner request. */
export async function deliverLifecycle(storage, access, transport = (...args) => globalThis.fetch(...args)) {
    const entry = await readLifecycle(storage, access);
    if (!entry || entry.state === 'committed' || entry.state === 'blocked')
        return entry;
    let outcome;
    if (!access.ownerToken || !access.serverKey) {
        outcome = { state: 'auth_required', reason: 'credentials_unavailable' };
    }
    else {
        const base = new URL(access.studioOrigin);
        if (base.protocol !== 'https:' || base.username || base.password || base.pathname !== '/' || base.search || base.hash)
            throw new Error('Invalid trusted Studio origin');
        const url = `${base.origin}/api/v1/app-runtime/${encodeURIComponent(access.installation)}/actions/sermo_update_recording/execute`;
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 5000);
        try {
            const response = await transport(url, { method: 'POST', redirect: 'manual', signal: controller.signal,
                headers: { 'Authorization': `Bearer ${access.ownerToken}`, 'X-IntegriByte-Server-Key': access.serverKey, 'Content-Type': 'application/json' },
                body: JSON.stringify(entry.request) });
            const httpStatus = response.status;
            if (httpStatus !== 200) { try { await response.body?.cancel(); } catch {} }
            if (httpStatus === 200) {
                let receipt = null;
                try {
                    receipt = verifiedReceipt(await readReceipt(response), entry.request);
                }
                catch { /* uncertain; retry exact request */ }
                outcome = receipt ? { state: 'committed', httpStatus, receipt } : { state: 'pending', httpStatus, reason: 'unverified_receipt' };
            }
            else if (httpStatus === 401)
                outcome = { state: 'auth_required', httpStatus, reason: 'authorization_rejected' };
            else if ([403, 404, 409, 413, 422].includes(httpStatus))
                outcome = { state: 'blocked', httpStatus, reason: 'explicit_rejection' };
            else if (httpStatus >= 500 || httpStatus === 429 || httpStatus === 408)
                outcome = { state: 'pending', httpStatus, reason: 'uncertain_or_retryable' };
            else
                outcome = { state: 'blocked', httpStatus, reason: 'unexpected_http_status' };
        }
        catch {
            outcome = { state: 'pending', reason: 'transport_uncertain' };
        }
        finally {
            clearTimeout(timer);
        }
    }
    return storage.transaction(async (txn) => {
        const current = await txn.get(keyFor(access));
        if (!current)
            throw new Error('Lifecycle journal missing');
        assertScope(current, access);
        if (JSON.stringify(current.request) !== JSON.stringify(entry.request))
            throw new Error('Lifecycle intent changed');
        // Never downgrade a committed receipt, and allow a concurrently returned
        // verified receipt to supersede a prior failure for the exact same request.
        if (current.state === 'committed' || (current.state === 'blocked' && outcome.state !== 'committed'))
            return current;
        const next = { installation: current.installation, ownerScope: current.ownerScope, request: current.request, state: current.state, ...outcome };
        await txn.put(keyFor(access), next);
        return next;
    });
}

async function readReceipt(response) {
    const reader = response.body?.getReader();
    if (!reader) throw Error('missing_receipt');
    const decoder = new TextDecoder('utf-8', {fatal:true});
    let size = 0, text = '';
    for (;;) {
        const {done, value} = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > 32768) { await reader.cancel(); throw Error('oversized_receipt'); }
        text += decoder.decode(value, {stream:true});
    }
    return JSON.parse(text + decoder.decode());
}
export function lifecycleIdentity(room, env) {
    return {installation:env.SERMON_STUDIO_INSTALLATION_KEY, ownerScope:JSON.stringify([room.organization_id,room.owner_id]),channelKey:room.channel_key};
}
export function lifecycleStatus(entry) {
    if (!entry) return null;
    return {state:entry.state,...(entry.httpStatus!==undefined?{http_status:entry.httpStatus}:{}),...(entry.reason?{reason:entry.reason}:{}),...(entry.receipt?{receipt_status:entry.receipt.status,changed:entry.receipt.changed,updated_fields:entry.receipt.updated_fields}:{})};
}
