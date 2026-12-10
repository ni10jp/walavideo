import distribution from '../distribution.json' with { type: 'json' };

const archives = new Map(distribution.archives.map(archive => [archive.name, archive]));
const headers = { 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', 'X-Content-Type-Options': 'nosniff' };
const failure = status => new Response(null, { status, headers });
const json = value => Response.json(value, { headers });

export default {
  async fetch(request, env) {
    try {
      return await handle(request, env);
    } catch {
      // Never expose credentials, upstream errors, or signed URLs in errors or logs.
      return failure(500);
    }
  },
};

async function handle(request, env) {
  const url = new URL(request.url);
  if (url.protocol !== 'https:') return failure(400);
  if (request.method === 'GET' && url.pathname === '/terms') return json(distribution.documents);
  // This endpoint is for the native app, not cross-site browser requests.
  if (request.headers.has('Origin')) return failure(403);
  // Per-location service-wide throttling. The Workers Free daily cap also applies.
  if (!(await env.REQUEST_LIMIT.limit({ key: 'walavideo-model-distribution' })).success) return failure(429);
  if (request.method !== 'POST' || url.pathname !== '/downloads') return failure(404);
  if (request.headers.get('Content-Type') !== 'application/json') return failure(415);
  const reader = request.body?.getReader();
  if (!reader) return failure(400);
  let body = new Uint8Array();
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    if (body.length + value.length > 1024) { await reader.cancel(); return failure(413); }
    const next = new Uint8Array(body.length + value.length);
    next.set(body); next.set(value, body.length); body = next;
  }
  let consent;
  try { consent = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(body)); }
  catch { return failure(400); }
  if (consent?.accepted !== true || consent.termsRevision !== distribution.termsRevision) return failure(403);
  const archive = archives.get(consent.archive);
  if (!archive) return failure(404);
  if (!env.HF_READ_TOKEN) return failure(503);

  // Only this owner's published, gated repository and its pinned revision can be requested.
  const source = `https://huggingface.co/ni10jp/walavideo-sfx-coreai/resolve/${archive.key}`;
  const response = await fetch(source, {
    method: 'HEAD', redirect: 'manual', cache: 'no-store',
    headers: { Authorization: `Bearer ${env.HF_READ_TOKEN}` },
  });
  // Do not follow redirects with the repository credential or proxy model bytes through the Worker.
  if (response.status !== 302
      || response.headers.get('X-Linked-Etag')?.replaceAll('"', '') !== archive.sha256
      || response.headers.get('X-Linked-Size') !== String(archive.bytes)) return failure(502);
  const location = response.headers.get('Location');
  if (!location) return failure(502);
  const download = new URL(location);
  const expires = download.searchParams.get('Expires');
  if (download.protocol !== 'https:' || !distribution.downloadHosts.includes(download.hostname)
      || download.port || download.username || download.password || download.hash
      || !/^\d+$/.test(expires ?? '') || Number(expires) <= Math.floor(Date.now() / 1000)
      || !download.searchParams.get('Signature') || !download.searchParams.get('Policy')
      || !download.searchParams.get('Key-Pair-Id')) return failure(502);
  return json({ url: download.href });
}
