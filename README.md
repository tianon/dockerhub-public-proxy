# Docker Hub "Public" Proxy

A simple no-auth-round-trip-necessary proxy for public Docker Hub resources (especially image repository manifests and blobs).

The goal is to be able to put this behind something that will cache aggressively (like Cloudflare, for example).

If the URL we're proxying includes `sha256:`, it's likely a content-addressable digest (either pulling a manifest by digest or pulling a content blob), and the `sha256:xxx` portion is explicitly a hash of the requested content and thus is explicitly infinitely cacheable by definition (literally cannot change or else the digest would have to change too).

We also do a small amount of `Accept:` header munging such that `curl` is usable out-of-the-box without explicitly setting the `Accept:` header (we only support clients that accept manifest lists -- if your client doesn't, YMMV while using this and don't be surprised if things break).  This is also important because Cloudflare (and likely others) don't support `Vary:` headers for varying cache (first come, first served, only cached).

Docker Hub redirects blob requests to a CDN (which can't be passed along an `Authorization:` header), so the proxy never carries blob data itself, and we're safe there from a no-auth-token perspective too.

## Implementation

This is NGINX and [njs](https://nginx.org/en/docs/njs/), built `FROM nginx` (njs ships as a dynamic module in the default Debian-based official images, so nothing extra gets installed).

- `dockerhub-public-proxy.js` fetches a registry token for the requested repository and hands the request to an ordinary `proxy_pass` (so the response streams, redirects are not followed, and so on).
- Tokens come from a `proxy_cache`d subrequest (keyed on the repository, shared between workers, with a cache lock), so a burst of requests for a repository we have no token for yet makes exactly one token request, and nothing ever blocks a worker while waiting on the token service.
- A request for a tag (anything under `manifests/` that is not a digest) is turned into a `HEAD` upstream and then a redirect to the digest it resolved to, which is the part that can be cached.
- If the registry rejects a token we thought was good, we refresh it and retry once.
- Client request headers (`Authorization`, `Cookie`, `X-Forwarded-*`, ...) are never passed upstream.

The configuration is in `templates/` (rendered by the official image's entrypoint, so it picks up the environment variables below and the system's DNS resolvers), `nginx.conf` (the stock one plus `load_module`), and `dockerhub-public-proxy.js`.

| variable | default |
| --- | --- |
| `DOCKERHUB_PUBLIC_PROXY_LISTEN` | `3000` |
| `DOCKERHUB_PUBLIC_PROXY_REGISTRY` / `DOCKERHUB_PUBLIC_PROXY_REGISTRY_HOST` | `https://registry-1.docker.io` / `registry-1.docker.io` |
| `DOCKERHUB_PUBLIC_PROXY_AUTH` / `DOCKERHUB_PUBLIC_PROXY_AUTH_HOST` | `https://auth.docker.io` / `auth.docker.io` |
| `DOCKERHUB_PUBLIC_PROXY_USER_AGENT` | `https://github.com/tianon/dockerhub-public-proxy` (must not contain `"` or `$`) |
| `DOCKERHUB_PUBLIC_PROXY_CREDENTIALS` | (none) |

`DOCKERHUB_PUBLIC_PROXY_CREDENTIALS` is optional configuration for Docker Hub credentials to help with [rate limiting](https://docs.docker.com/docker-hub/download-rate-limit/): one `username:password` per line, and one is picked at random for each token request (so a few of them spread the load).  It is read by `dockerhub-public-proxy.js` straight from the environment (never rendered into a configuration file), and is only used for the token requests.

**WARNING**: this will allow unauthenticated access for anyone who can hit the proxy to anything this user has access to, so please use it with care!!

## Testing

The tests are installed in the image:

```console
$ docker build --pull --tag dockerhub-public-proxy .
$ docker run --rm dockerhub-public-proxy dockerhub-public-proxy-test
```

That starts a mock Docker Hub (a registry and a token service, see `test/mock/`) inside the container, starts the real, as-shipped NGINX through the image's own entrypoint (so the templates are rendered exactly like they are in real use) pointed at the mock, and runs the scripts in `test/` against it: the usual behavior (tags, digests, blobs, errors, rate limits, token revocation, header leakage), concurrency (a burst of requests makes one token request, and a slow token service does not hold anything else up), and credentials with a custom user agent.  The output is [TAP](https://testanything.org/), with one subtest per script, so anything that reads TAP can read it (`prove` included).

Add `-e LIVE=1` to also run a short smoke test against the real Docker Hub (which needs network access, and counts against its rate limits), or `-e LIVE=only` to run just that.  If `-e DOCKERHUB_PUBLIC_PROXY_CREDENTIALS` is set too, the smoke test uses those credentials (and checks that Docker Hub really did see them, which the mock cannot tell you).
