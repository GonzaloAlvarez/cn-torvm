# cn-torvm — the Wisp proxy image (it only ever talks SOCKS to the Tor
# container). iptables is baked in: nothing is installed at container start.
FROM node:24-bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends iptables \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund && npm cache clean --force
COPY server.mjs tor-socket.mjs probe.mjs egress-init.sh ./
RUN chmod 0755 egress-init.sh
ENV NODE_ENV=production
# Root only for the iptables rules; egress-init.sh drops to RUN_UID.
ENTRYPOINT ["/app/egress-init.sh"]
