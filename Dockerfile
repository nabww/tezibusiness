#
# Production image for tezibusiness.com.
# The site is a static Vite + React build, so Node.js is only needed at build time;
# the runtime image is unprivileged Nginx serving the files in dist/.
#
#   docker build -t tezibusiness-web:local .
#   (or use compose.yaml / deploy.sh, see DEPLOYMENT.md)

# Base images. Node 24 is an LTS line; nginx-unprivileged's stable-alpine tag tracks the
# current Nginx stable branch and runs as uid 101 instead of root. Override with --build-arg
# (for example pinned to a digest) if you need fully reproducible base images.
ARG NODE_IMAGE=node:24-alpine
ARG NGINX_IMAGE=nginxinc/nginx-unprivileged:stable-alpine

# ---------------------------------------------------------------------------
# Build stage: install exact dependencies from package-lock.json and run `vite build`.
# ---------------------------------------------------------------------------
FROM ${NODE_IMAGE} AS build
WORKDIR /app

ENV CI=true \
    NPM_CONFIG_AUDIT=false \
    NPM_CONFIG_FUND=false \
    NPM_CONFIG_UPDATE_NOTIFIER=false

# Dependency layer first so it is cached until package*.json changes.
COPY package.json package-lock.json ./
RUN npm ci && npm cache clean --force

COPY . .
# .htaccess is only for the old Apache shared hosting; Nginx never reads it, so leave it out.
RUN npm run build && rm -f dist/.htaccess

# ---------------------------------------------------------------------------
# Runtime stage: static files + Nginx config only. No Node.js, no source, no secrets.
# ---------------------------------------------------------------------------
FROM ${NGINX_IMAGE} AS runtime

USER root
# Remove the image's default welcome pages, then add the build output and config.
# Files stay owned by root (read-only for the nginx user).
RUN rm -rf /usr/share/nginx/html/*
COPY docker/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY docker/nginx/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY --from=build /app/dist/ /usr/share/nginx/html/
USER 101

# The container listens on port 80 as uid 101. Docker allows this by default
# (net.ipv4.ip_unprivileged_port_start=0 in the container's network namespace);
# compose.yaml also sets that sysctl explicitly.
EXPOSE 80

# Fetch the real page and check it is the app shell, not just that Nginx answers.
HEALTHCHECK --interval=10s --timeout=5s --start-period=15s --retries=3 \
  CMD wget -q -O - http://127.0.0.1/ | grep -q '<div id="root">' || exit 1

# Commit SHA for diagnostics (docker inspect). Kept last so it never invalidates the build cache above.
ARG GIT_SHA=unknown
LABEL org.opencontainers.image.title="tezibusiness-web" \
      org.opencontainers.image.description="tezibusiness.com marketing site (static React build served by Nginx)" \
      org.opencontainers.image.source="https://github.com/nabww/tezibusiness" \
      org.opencontainers.image.revision="${GIT_SHA}"
