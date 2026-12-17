// njs half of dockerhub-public-proxy: fetch+cache a token per repo (via a proxy_cache'd subrequest), then hand the real request to a native proxy_pass location.
const REPO_REST = /^\/v2\/([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+)\/([A-Za-z0-9._:\/-]+)$/;
const INTERNAL = /^\/_up\/(pass|tag)(\/v2\/.*)$/;
const DIGEST = /^sha256:[a-f0-9]{64}$/;

// optional configuration for Docker Hub credentials to help with rate limiting, one "username:password" per line
// WARNING: this will allow unauthenticated access for anyone who can hit the proxy to anything this user has access to, so please use it with care!!
// https://docs.docker.com/docker-hub/download-rate-limit/
// (read from the environment here instead of from the configuration, so the secret is never rendered into a file; nginx.conf has the matching "env" directive)
function credential() {
	const creds = (process.env.DOCKERHUB_PUBLIC_PROXY_CREDENTIALS || '').split('\n').map((s) => s.trim()).filter((s) => s);
	if (!creds.length) {
		return null;
	}
	// token requests only happen when the (shared) token cache misses, so spreading randomly (instead of strictly taking turns) is just as even and needs no state
	return creds[Math.floor(Math.random() * creds.length)];
}

async function fetchToken(r, repo, refresh) {
	const args = [];
	if (refresh) {
		args.push('refresh=1');
	}
	const cred = credential();
	if (cred) {
		// (not URL-encoded on purpose: nginx's $arg_* are raw, and base64 has no "&" in it)
		args.push('cred=' + Buffer.from(cred).toString('base64'));
	}
	const res = await r.subrequest('/_token_fetch/' + repo, { args: args.join('&') });
	if (res.status !== 200) {
		throw new Error('token endpoint returned ' + res.status + ' for ' + repo);
	}
	const tok = JSON.parse(res.responseText).token;
	if (!tok) {
		throw new Error('no token in token endpoint response for ' + repo);
	}
	return tok;
}

function target(r, kind, path) {
	const args = r.variables.args;
	return '/_up/' + kind + path + (args ? '?' + args : '');
}

async function route(r) {
	const m = REPO_REST.exec(r.uri);
	if (!m) {
		return r.return(404);
	}
	let tok;
	try {
		tok = await fetchToken(r, m[1], false);
	} catch (e) {
		r.error(e.message);
		return r.return(502);
	}
	r.variables.dockerhub_public_proxy_token = tok;
	// a tag (anything under manifests/ that is not a sha256: digest) gets resolved to a digest and redirected
	const tag = m[2].startsWith('manifests/') && !('/' + m[2]).includes('/sha256:');
	r.internalRedirect(target(r, tag ? 'tag' : 'pass', r.uri));
}

// error_page 401 target: one token refresh, then one retry of the same upstream request
async function retry(r) {
	const m = INTERNAL.exec(r.uri);
	if (!m || r.variables.dockerhub_public_proxy_retried) {
		return r.return(401);
	}
	const repo = /^\/v2\/([^/]+\/[^/]+)\//.exec(m[2])[1];
	try {
		r.variables.dockerhub_public_proxy_token = await fetchToken(r, repo, true);
	} catch (e) {
		r.error(e.message);
		return r.return(502);
	}
	r.variables.dockerhub_public_proxy_retried = '1';
	r.internalRedirect(target(r, m[1], m[2]));
}

// header filter for the HEAD-the-tag request: 200 + Docker-Content-Digest becomes a redirect to the digest
function tagHeaders(r) {
	r.headersOut['Content-Length'] = '0'; // we HEADed upstream, so there is never a body to go with any length it reported
	if (r.status !== 200) {
		return;
	}
	const digest = r.headersOut['Docker-Content-Digest'];
	if (!digest || !DIGEST.test(digest)) {
		r.status = 500;
		return;
	}
	r.status = 302;
	r.headersOut['Location'] = r.variables.dockerhub_public_proxy_path.replace(/[^\/]+$/, digest);
}

export default { route, retry, tagHeaders };
