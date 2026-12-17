# the mock Docker Hub (registry and token service) that the tests in the image run against
FROM golang:1.27-trixie AS mock
WORKDIR /src
COPY test/mock/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /mock .


FROM nginx:1.31-trixie

# njs (ngx_http_js_module.so) ships in the default (Debian, non-slim) official images, so nothing needs to be installed for the proxy itself
# (jq is for the tests)
RUN set -eux; \
	apt-get install --update -y --no-install-recommends jq; \
	apt-get dist-clean

RUN rm -f /etc/nginx/conf.d/default.conf
COPY nginx.conf /etc/nginx/nginx.conf
COPY dockerhub-public-proxy.js /etc/nginx/dockerhub-public-proxy.js
# the official entrypoint renders these into /etc/nginx/conf.d/ (substituting the environment variables below)
COPY templates/ /etc/nginx/templates/

# fills in NGINX_LOCAL_RESOLVERS from /etc/resolv.conf (the upstream hostnames are looked up at runtime, so nginx needs a "resolver")
ENV NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1

ENV DOCKERHUB_PUBLIC_PROXY_LISTEN=3000
ENV DOCKERHUB_PUBLIC_PROXY_REGISTRY=https://registry-1.docker.io DOCKERHUB_PUBLIC_PROXY_REGISTRY_HOST=registry-1.docker.io
ENV DOCKERHUB_PUBLIC_PROXY_AUTH=https://auth.docker.io DOCKERHUB_PUBLIC_PROXY_AUTH_HOST=auth.docker.io
ENV DOCKERHUB_PUBLIC_PROXY_USER_AGENT=https://github.com/tianon/dockerhub-public-proxy

# optional (and not set here, since it is a secret): DOCKERHUB_PUBLIC_PROXY_CREDENTIALS, one "username:password" per line

# the tests (see the README)
COPY --from=mock /mock /usr/local/lib/dockerhub-public-proxy/test/mock
COPY test/*.sh /usr/local/lib/dockerhub-public-proxy/test/
RUN ln -s /usr/local/lib/dockerhub-public-proxy/test/run.sh /usr/local/bin/dockerhub-public-proxy-test

EXPOSE 3000
